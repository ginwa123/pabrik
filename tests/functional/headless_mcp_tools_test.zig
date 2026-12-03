//! `pabrik headless mcp-tools` — the CLI contract for the schema dump; the schema-level proof lives in the unit tests.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const harness = @import("harness.zig");

const gpa = testing.allocator;
const io = testing.io;

const Run = struct {
    code: ?u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// Spawn the real binary in an isolated `$HOME`; `runPabrikCommand` races `wait`.
fn run(home: []const u8, argv: []const []const u8) !Run {
    const bin = harness.resolvePabrikBin(io, gpa) catch |err| switch (err) {
        error.BinaryNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(bin);

    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.append(gpa, bin);
    try full.appendSlice(gpa, argv);

    const stdout_path = try std.fs.path.join(gpa, &.{ home, ".cmd-stdout" });
    defer gpa.free(stdout_path);
    const stderr_path = try std.fs.path.join(gpa, &.{ home, ".cmd-stderr" });
    defer gpa.free(stderr_path);

    var out_file = try std.Io.Dir.cwd().createFile(io, stdout_path, .{});
    defer out_file.close(io);
    var err_file = try std.Io.Dir.cwd().createFile(io, stderr_path, .{});
    defer err_file.close(io);

    var env = try std.process.Environ.createMap(harness.currentEnviron(), gpa);
    defer env.deinit();
    // Same isolation a harness server gets: HOME plus the XDG vars inside one tempdir.
    const xdg_config = try std.fs.path.join(gpa, &.{ home, ".config" });
    defer gpa.free(xdg_config);
    const xdg_state = try std.fs.path.join(gpa, &.{ home, ".local", "state" });
    defer gpa.free(xdg_state);
    const xdg_data = try std.fs.path.join(gpa, &.{ home, ".local", "share" });
    defer gpa.free(xdg_data);
    const xdg_cache = try std.fs.path.join(gpa, &.{ home, ".cache" });
    defer gpa.free(xdg_cache);
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg_config);
    try env.put("XDG_STATE_HOME", xdg_state);
    try env.put("XDG_DATA_HOME", xdg_data);
    try env.put("XDG_CACHE_HOME", xdg_cache);
    // A 5 MB catalog fetch / a rustfs child is not what this suite measures.
    try env.put("PABRIK_MODEL_CATALOG_FETCH", "0");
    try env.put("PABRIK_STORAGE_BACKEND", "fs");

    var child = try std.process.spawn(io, .{
        .argv = full.items,
        .environ_map = &env,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    const term = child.wait(io) catch return error.RunFailed;

    const stdout = try std.Io.Dir.cwd().readFileAlloc(io, stdout_path, gpa, .limited(1 << 20));
    errdefer gpa.free(stdout);
    const stderr = try std.Io.Dir.cwd().readFileAlloc(io, stderr_path, gpa, .limited(1 << 20));

    return .{
        .code = switch (term) {
            .exited => |c| c,
            else => null,
        },
        .stdout = stdout,
        .stderr = stderr,
    };
}

/// An isolated `$HOME`, empty of configuration unless the test writes one.
fn setupHome() ![]u8 {
    const dir = try harness.makeScratchDir(gpa);
    errdefer gpa.free(dir);
    const cfg_dir = try std.fs.path.join(gpa, &.{ dir, ".config", "pabrik" });
    defer gpa.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    return dir;
}

fn freeHome(dir: []u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    gpa.free(dir);
}

test "headless mcp-tools refuses to invent tools when no server is configured" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const home = try setupHome();
    defer freeHome(home);

    var r = try run(home, &.{ "headless", "mcp-tools" });
    defer r.deinit();

    // Nothing to list is an error, not an empty success: a caller scripting "did my server expose the tool?" must be able to branch on the exit code.
    try testing.expect(r.code != null and r.code.? != 0);
    // stdout stays the machine-readable channel — and it stays empty on failure.
    try testing.expectEqual(@as(usize, 0), r.stdout.len);
    try testing.expect(std.mem.indexOf(u8, r.stderr, "no MCP servers are configured") != null);
}

test "headless mcp-tools is documented in the usage text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const home = try setupHome();
    defer freeHome(home);

    var r = try run(home, &.{ "headless", "help" });
    defer r.deinit();

    try testing.expectEqual(@as(?u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "headless mcp-tools") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "--server <name>") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "headless mcp-call") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "--tool <tool>") != null);
}

test "headless mcp-call refuses to guess the tool it should call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const home = try setupHome();
    defer freeHome(home);

    // `--server` without `--tool` (and vice versa) is reported as a usage error, never as a call.
    for ([_][]const []const u8{
        &.{ "headless", "mcp-call", "--server", "fokus" },
        &.{ "headless", "mcp-call", "--tool", "issue_update" },
    }) |argv| {
        var r = try run(home, argv);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 0), r.stdout.len);
        try testing.expect(std.mem.indexOf(u8, r.stderr, "unknown subcommand or flag") != null);
    }
}
