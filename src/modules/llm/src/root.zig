//! `llm` — the LLM transport as a standalone package: std and kabelweb only.

pub const agent = @import("agent.zig");
pub const Agent = agent.Agent;
pub const AgentCall = agent.AgentCall;
pub const AgentMessage = agent.AgentMessage;
pub const AgentTool = agent.AgentTool;
pub const CallResponse = agent.CallResponse;
pub const StreamChunk = agent.StreamChunk;
pub const StreamCallback = agent.StreamCallback;
pub const StreamingAggregator = agent.StreamingAggregator;
pub const FinishReason = agent.FinishReason;
pub const Usage = agent.Usage;
pub const ToolCall = agent.ToolCall;
pub const ToolCallDelta = agent.ToolCallDelta;
pub const ContentPart = agent.ContentPart;
pub const FilePart = agent.FilePart;
pub const ImageUrl = agent.ImageUrl;
pub const VideoUrl = agent.VideoUrl;
pub const Role = agent.Role;
pub const HttpOptions = agent.HttpOptions;

pub const log = @import("log.zig");
pub const LogSink = log.LogSink;
pub const LogLevel = log.LogLevel;

pub const tool = @import("tool.zig");
pub const tools = @import("tools.zig");
pub const exec_context = @import("exec_context.zig");
pub const ExecContext = exec_context.ExecContext;
pub const FileHooks = exec_context.FileHooks;
pub const shell_core = @import("shell_core.zig");
pub const portable = @import("portable.zig");
pub const file_attachments = @import("file_attachments.zig");
pub const tool_args_repair = @import("tool_args_repair.zig");
pub const opencode = @import("opencode.zig");
pub const image = @import("image.zig");
pub const sanitize = @import("sanitize.zig");
pub const run_captured = @import("run_captured.zig");

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
