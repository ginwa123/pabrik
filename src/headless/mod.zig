//! `pabrik headless` — run the real backend with NO HTTP server and NO port.

const std = @import("std");

pub const args = @import("args.zig");
pub const boot = @import("boot.zig");
pub const run = @import("run.zig");
pub const sessions = @import("sessions.zig");
pub const mcp = @import("mcp.zig");
pub const documents = @import("documents.zig");
pub const storage = @import("storage.zig");
pub const usage = @import("usage.zig");
pub const messages_admin = @import("messages_admin.zig");
pub const group = @import("group.zig");
pub const memories = @import("memories.zig");
pub const workspace_items = @import("workspace_items.zig");
pub const mcp_oauth = @import("mcp_oauth.zig");
pub const oidc = @import("oidc.zig");
pub const shell_exec = @import("shell_exec.zig");
pub const compaction = @import("compaction.zig");
pub const agents = @import("agents.zig");

/// The subcommand to run, with its arguments already parsed.
pub const Command = union(enum) {
    /// One agentic turn: send a message, wait for the assistant reply.
    run: args.RunArgs,
    /// List recent sessions.
    sessions: args.SessionsArgs,
    /// Print one session's messages.
    messages: args.MessagesArgs,
    /// Read or change document folders (Migration 140).
    documents: args.DocumentsArgs,
    usage: args.UsageArgs,
    /// Delete, restore or drop one `llm_history` row.
    message: args.MessageArgs,
    /// Read or change a multi-agent session: its roster and who speaks next.
    group: args.GroupArgs,
    /// Read or write the object store (document bodies).
    storage: args.StorageArgs,
    /// Read or change a workspace's saved memories.
    memories: args.MemoriesArgs,
    /// Read or change a project row's icon (Migration 147).
    workspace_items: args.WorkspaceItemsArgs,
    /// Authorize a remote MCP server over OAuth 2.1.
    mcp_oauth: args.McpOAuthArgs,
    /// Inspect an OIDC provider (discovery, authorize URL) with no server.
    oidc: args.OidcArgs,
    /// One command through the agent's sandboxed spawn path.
    shell_exec: args.ShellExecArgs,
    /// Register an MCP server through the agent tool's own path.
    mcp_add: args.McpAddArgs,
    /// Print the `tools/list` schema the model is shown, for one MCP server or all of them.
    mcp_tools: args.McpToolsArgs,
    /// Call one MCP tool through the same dispatch a turn uses.
    mcp_call: args.McpCallArgs,
    /// Compact one session through the `compaction` agent tool's path.
    compaction: args.CompactionArgs,
    /// The configured agents, and the one a call would actually use.
    agents: args.AgentsArgs,
    /// Print the usage text.
    help,
    /// The argv was rejected; `failure` says why.
    invalid: args.Failure,
};

/// Parse `argv` (WITHOUT argv[0] and WITHOUT the leading `headless` word) into a `Command`.
pub fn parseCommand(argv: []const []const u8) args.ParseError!Command {
    return switch (try args.parse(argv)) {
        .run => |a| .{ .run = a },
        .sessions => |a| .{ .sessions = a },
        .messages => |a| .{ .messages = a },
        .documents => |a| .{ .documents = a },
        .usage => |a| .{ .usage = a },
        .message => |a| .{ .message = a },
        .group => |a| .{ .group = a },
        .storage => |a| .{ .storage = a },
        .memories => |a| .{ .memories = a },
        .workspace_items => |a| .{ .workspace_items = a },
        .mcp_oauth => |a| .{ .mcp_oauth = a },
        .oidc => |a| .{ .oidc = a },
        .shell_exec => |a| .{ .shell_exec = a },
        .mcp_add => |a| .{ .mcp_add = a },
        .mcp_tools => |a| .{ .mcp_tools = a },
        .mcp_call => |a| .{ .mcp_call = a },
        .compaction => |a| .{ .compaction = a },
        .agents => |a| .{ .agents = a },
        .help => .help,
        .invalid => |f| .{ .invalid = f },
    };
}

test "parseCommand: maps every Outcome variant onto a Command" {
    try std.testing.expect((try parseCommand(&.{"help"})) == .help);
    try std.testing.expect((try parseCommand(&.{}) == .help));
    const r = try parseCommand(&.{ "run", "hi" });
    try std.testing.expectEqualStrings("hi", r.run.message);
    const bad = try parseCommand(&.{"nope"});
    const docs = try parseCommand(&.{ "documents", "list", "--workspace", "ws_1" });
    try std.testing.expect(docs == .documents);
    const usage_cmd = try parseCommand(&.{ "usage", "--workspace", "ws_1", "--range", "1d" });
    try std.testing.expectEqualStrings("1d", usage_cmd.usage.range);
    const store_cmd = try parseCommand(&.{ "storage", "get", "--key", "k.md" });
    try std.testing.expect(store_cmd == .storage);
    try std.testing.expectEqualStrings("k.md", store_cmd.storage.key);
    try std.testing.expect(bad == .invalid);
}
