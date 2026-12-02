//! `pabrik headless mcp-add` registers an MCP server; `mcp-tools` prints the schema the model is shown for each one.

const std = @import("std");
const pabrikcore = @import("pabrikcore");

const args = @import("args.zig");
const boot_mod = @import("boot.zig");

pub fn addServer(
    allocator: std.mem.Allocator,
    backend: *boot_mod.Backend,
    a: args.McpAddArgs,
) ![]u8 {
    var temperature: f32 = 0;
    var thinking = false;

    const ctx = pabrikcore.agent_loop_tools.ToolExecContext{
        .allocator = allocator,
        .io = backend.io,
        .db = backend.ctx.db,
        .logger = backend.logger,
        .session_id = a.session_id,
        .model = "",
        .cwd = "",
        .api_key = "",
        .base_url = "",
        .config = backend.llm_config_ptr,
        .agent_temperature = &temperature,
        .is_thinking = &thinking,
        .environment = backend.environment,
    };

    const arguments = try std.json.Stringify.valueAlloc(allocator, .{
        .name = a.name,
        .transport = a.transport,
        .command = a.command,
        .args = a.args,
        .url = a.url,
    }, .{});
    defer allocator.free(arguments);

    const tc = pabrikcore.agent.ToolCall{
        .id = "headless-mcp-add",
        .function = .{ .name = "add_mcp_server", .arguments = arguments },
    };

    const result = try pabrikcore.add_mcp_server.execAddMcpServer(ctx, tc);
    if (result.output_allocated) return @constCast(result.output);
    return allocator.dupe(u8, result.output);
}

/// One MCP tool's arguments in the provider's shape: name-keyed `properties` plus `required`.
const WireParameters = struct {
    properties: []const pabrikcore.tool_models.ToolProperty,
    required: []const []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("object");
        try stringify.objectField("properties");
        try stringify.beginObject();
        for (self.properties) |prop| {
            try stringify.objectField(prop.name);
            try stringify.beginObject();
            try stringify.objectField("type");
            try stringify.write(prop.type);
            try stringify.objectField("description");
            try stringify.write(prop.description);
            try stringify.endObject();
        }
        try stringify.endObject();
        try stringify.objectField("required");
        try stringify.write(self.required);
        try stringify.endObject();
    }
};

const WireTool = struct {
    name: []const u8,
    description: []const u8,
    parameters: WireParameters,
};

const WireReport = struct {
    /// The `--server` filter, or "" when every server was asked.
    server: []const u8,
    /// How many tools survived the filter.
    count: usize,
    tools: []const WireTool,
};

/// The tools `pabrik headless mcp-tools` reports: every MCP tool the model would be shown, optionally narrowed to one server.
pub fn toolsList(
    allocator: std.mem.Allocator,
    backend: *boot_mod.Backend,
    a: args.McpToolsArgs,
) ![]u8 {
    const servers = backend.llm_config_ptr.mcpServers() orelse return error.NoMcpServers;

    // The production path: one tools/list pass over every configured server, converted into the AgentTool the turn's prompt builder hands to the model.
    const fetched = try pabrikcore.agent_prompts.buildMCPToolsRun(allocator, servers, null, .{});
    const tools = fetched orelse &[_]pabrikcore.tool_models.AgentTool{};

    var wire: std.ArrayList(WireTool) = .empty;
    defer wire.deinit(allocator);
    for (tools) |tool| {
        if (a.server.len > 0 and !belongsToServer(tool.function.name, a.server)) continue;
        try wire.append(allocator, .{
            .name = tool.function.name,
            .description = tool.function.description,
            .parameters = .{
                .properties = tool.function.parameters.properties,
                .required = tool.function.parameters.required,
            },
        });
    }

    return std.json.Stringify.valueAlloc(allocator, WireReport{
        .server = a.server,
        .count = wire.items.len,
        .tools = wire.items,
    }, .{});
}

/// Whether `name` (`mcp_<server>_<tool>`) belongs to `server` — the same split `handle_mcp_tool` dispatches on: the segment between the first two underscores.
fn belongsToServer(name: []const u8, server: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "mcp_")) return false;
    const after = name["mcp_".len..];
    const idx = std.mem.indexOf(u8, after, "_") orelse return false;
    return std.mem.eql(u8, after[0..idx], server);
}
