//! `pabrik headless shell-exec` — run one command through the same spawn path as the agent's shell tool, with no HTTP server. Used to verify the sandbox uid/env from the deployed pod: `pabrik headless shell-exec -- id -u`.

const std = @import("std");
const shell = @import("../modules/agent/tools/shell.zig");
const args_mod = @import("args.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, a: args_mod.ShellExecArgs) ![]u8 {
    const result = try shell.execute_shell(allocator, io, &.{ "sh", "-c" }, .{
        .command = a.command,
        .cwd = "/",
        .timeout = 60,
        .mode = .foreground,
    });
    defer {
        allocator.free(result.command);
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    return std.json.Stringify.valueAlloc(allocator, .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = result.exit_code,
    }, .{});
}
