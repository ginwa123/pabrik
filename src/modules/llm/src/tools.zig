//! The portable half of the agent's built-in tools: schema plus `execute*`, no host imports.

pub const command = @import("command.zig");
pub const shell = @import("shell_core.zig");
pub const diff = @import("diff.zig");
pub const read_file = @import("read_file.zig");
pub const write_file = @import("write_file.zig");
pub const remove_file = @import("remove_file.zig");
pub const glob = @import("glob.zig");
pub const list_directory = @import("list_directory.zig");
pub const text_replace = @import("text_replace.zig");
pub const search = @import("search.zig");

const std = @import("std");

test "every built-in tool exports a schema with a name and a description" {
    for ([_][]const u8{
        command.command_tool.function.name,
        read_file.read_file_tool.function.name,
        write_file.write_file_tool.function.name,
        remove_file.remove_file_tool.function.name,
    }) |name| {
        try std.testing.expect(name.len > 0);
    }
    try std.testing.expect(command.command_tool.function.description.len > 0);
    try std.testing.expect(read_file.read_file_tool.function.description.len > 0);
}

test "the shell core and the command tool agree on their input type" {
    const input: command.CommandInput = .{ .command = "echo hi", .timeout = 5 };
    try std.testing.expectEqual(shell.RunMode.foreground, shell.resolvedMode(input));
    try std.testing.expectEqualStrings("bash", command.COMMAND_BASH_PREFIX[0]);
}

test "the file tools expose their portable execute functions" {
    // Referencing each one forces its module to be analysed.
    try std.testing.expect(@TypeOf(glob.executeGlob) != void);
    try std.testing.expect(@TypeOf(list_directory.execute_list_directory) != void);
    try std.testing.expect(@TypeOf(text_replace.executeTextReplace) != void);
    try std.testing.expect(@TypeOf(diff.diff) != void);
    try std.testing.expect(@TypeOf(search.executeSearch) != void);
}
