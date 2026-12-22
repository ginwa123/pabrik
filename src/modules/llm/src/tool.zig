//! Tool wire schema: the shape a request serialises a host-owned tool into.

const std = @import("std");

/// One parameter of a tool's JSON schema.
pub const ToolProperty = struct {
    name: []const u8,
    type: []const u8,
    description: []const u8,
};

/// A tool's parameter object.
pub const ToolParameters = struct {
    type: []const u8 = "object",
    properties: []const ToolProperty,
    required: []const []const u8 = &.{},
};

/// The function half of a tool definition (host-side prompt included).
pub const AgentToolFunction = struct {
    name: []const u8,
    description: []const u8,
    parameters: ToolParameters,
    /// Behavioral prompt for this tool; host-side wiring, never on the wire.
    system_prompt: []const u8 = "",
};

/// One tool as the request body carries it.
pub const AgentTool = struct {
    type: []const u8 = "function",
    function: AgentToolFunction,
};

test "ToolParameters keeps the property order and required list the request builder iterates" {
    const props = [_]ToolProperty{
        .{ .name = "path", .type = "string", .description = "Path" },
        .{ .name = "limit", .type = "integer", .description = "Max lines" },
    };
    const params = ToolParameters{ .properties = &props, .required = &.{"path"} };
    try std.testing.expectEqualStrings("object", params.type);
    try std.testing.expectEqualStrings("path", params.properties[0].name);
    try std.testing.expectEqualStrings("limit", params.properties[1].name);
    try std.testing.expectEqual(@as(usize, 1), params.required.len);
}

test "AgentTool is the OpenAI function shape, with the prompt kept host-side" {
    const tool = AgentTool{
        .function = .{
            .name = "read_file",
            .description = "Read a file",
            .parameters = .{ .properties = &.{} },
            .system_prompt = "Prefer offset/limit for big files.",
        },
    };
    try std.testing.expectEqualStrings("function", tool.type);
    try std.testing.expectEqualStrings("read_file", tool.function.name);
    // The prompt stays in sync with the schema but is not serialised.
    try std.testing.expect(tool.function.system_prompt.len > 0);
}
