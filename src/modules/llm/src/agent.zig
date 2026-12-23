//! The LLM transport: request builders, SSE parsers and the aggregator; no pabrik import.

const std = @import("std");
const json = std.json;
const Reader = std.Io.Reader;
const custom_http_client = @import("kabelweb").client;
const args_repair = @import("tool_args_repair.zig");
const file_attachments = @import("file_attachments.zig");
const opencode_mod = @import("opencode.zig");
const image = @import("image.zig");
const sanitize = @import("sanitize.zig");
const run_captured = @import("run_captured.zig");
const LogSink = @import("log.zig").LogSink;
const LogLevel = @import("log.zig").LogLevel;
pub const AgentTool = @import("tool.zig").AgentTool;
const ToolProperty = @import("tool.zig").ToolProperty;
const opencode_max_output_bytes: usize = 8 * 1024 * 1024;

/// Get current timestamp in milliseconds since epoch
fn timestampMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, 1_000_000));
}

/// Calculate elapsed time in milliseconds
fn elapsedMs(io: std.Io, start: i64) i64 {
    return timestampMs(io) - start;
}

/// Format duration for human-readable output
fn formatDuration(ms: i64) struct { value: i64, unit: []const u8 } {
    if (ms < 1000) return .{ .value = ms, .unit = "ms" };
    if (ms < 60000) return .{ .value = @divTrunc(ms, 1000), .unit = "s" };
    return .{ .value = @divTrunc(ms, 60000), .unit = "min" };
}

pub const UnresolvedIntentResult = struct {
    has_unresolved: bool,
    reason: ?[]const u8,
};

/// Content part types for multimodal messages (text, image_url, video_url, or file)
pub const ContentPart = struct {
    part_type: []const u8,
    text: ?[]const u8 = null,
    image_url: ?ImageUrl = null,
    video_url: ?VideoUrl = null,
    /// A document the model reads as a file.
    file: ?FilePart = null,
};

/// A document the model reads as a file: a PDF, or a rich binary document.
pub const FilePart = struct {
    filename: []const u8,
    mime: []const u8,
    b64: []const u8,

    /// The payload as a data URL — what OpenAI's `file_data` wants.
    pub fn dataUrl(self: @This(), allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ self.mime, self.b64 });
    }
};

/// The Chat Completions wire shape of a content part.
const ChatContentPart = struct {
    part_type: []const u8,
    text: ?[]const u8 = null,
    image_url: ?ImageUrl = null,
    video_url: ?VideoUrl = null,
    file: ?OpenAiFile = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.part_type);
        if (self.text) |t| {
            try stringify.objectField("text");
            try stringify.write(t);
        }
        if (self.image_url) |img| {
            try stringify.objectField("image_url");
            try img.jsonStringify(stringify);
        }
        if (self.video_url) |vid| {
            try stringify.objectField("video_url");
            try vid.jsonStringify(stringify);
        }
        if (self.file) |f| {
            try stringify.objectField("file");
            try f.jsonStringify(stringify);
        }
        try stringify.endObject();
    }
};

/// Map a file part to the Chat Completions wire shape.
fn chatFilePart(allocator: std.mem.Allocator, file: FilePart) !OpenAiFile {
    const kind = file_attachments.classify(file.filename, file.mime);
    if (!file_attachments.styleCarriesFile("openai", kind)) return error.UnsupportedFileType;
    return .{ .filename = file.filename, .file_data = try file.dataUrl(allocator) };
}

/// The OpenAI Chat Completions shape of a file part
pub const OpenAiFile = struct {
    filename: []const u8,
    file_data: []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("filename");
        try stringify.write(self.filename);
        try stringify.objectField("file_data");
        try stringify.write(self.file_data);
        try stringify.endObject();
    }
};

/// The Anthropic shape of a document part
pub const AnthropicDocument = struct {
    media_type: []const u8,
    data: []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("base64");
        try stringify.objectField("media_type");
        try stringify.write(self.media_type);
        try stringify.objectField("data");
        try stringify.write(self.data);
        try stringify.endObject();
    }
};

/// Image URL content for vision support
pub const ImageUrl = struct {
    url: ?[]const u8 = null,
    detail: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        if (self.url) |u| {
            try stringify.objectField("url");
            try stringify.write(u);
        }
        if (self.detail) |d| {
            try stringify.objectField("detail");
            try stringify.write(d);
        }
        try stringify.endObject();
    }
};

/// Video URL content for video understanding.
pub const VideoUrl = struct {
    url: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        if (self.url) |u| {
            try stringify.objectField("url");
            try stringify.write(u);
        }
        try stringify.endObject();
    }
};

/// Allowlisted video MIME suffixes (after `data:video/`). Locked 2026-09-18
pub fn isSupportedVideoMime(mime: []const u8) bool {
    if (std.mem.eql(u8, mime, "video/mp4")) return true;
    if (std.mem.eql(u8, mime, "video/webm")) return true;
    if (std.mem.eql(u8, mime, "video/quicktime")) return true;
    if (std.mem.eql(u8, mime, "video/x-msvideo")) return true;
    if (std.mem.eql(u8, mime, "video/x-matroska")) return true;
    return false;
}

/// Extract the `video/<suffix>` mime from a `data:video/...;base64,...` URL.
pub fn videoMimeFromDataUrl(url: []const u8) ?[]const u8 {
    const prefix = "data:video/";
    if (!std.mem.startsWith(u8, url, prefix)) return null;
    const after = url[prefix.len..];
    const sep = std.mem.indexOf(u8, after, ";base64,") orelse return null;
    if (sep == 0) return null;
    // Slice `video/<suffix>` out of the input (skip the `data:` scheme).
    return url["data:".len .. prefix.len + sep];
}

pub const ToolCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: FunctionCall,
};

pub const FunctionCall = struct {
    name: []const u8,
    arguments: []const u8,
};

pub const FinishReason = enum {
    stop,
    length,
    tool_calls,
    content_filter,
    tool,
    null,
    assistant,
    /// Not a provider value: persisted by the agentic loop when the assistant message ended with an `ask_user` block.
    awaiting_user,

    pub fn from_str(s: ?[]const u8) ?FinishReason {
        if (s == null) return .null;
        const str = s.?;
        if (std.mem.eql(u8, str, "stop")) return .stop;
        if (std.mem.eql(u8, str, "length")) return .length;
        if (std.mem.eql(u8, str, "tool_calls")) return .tool_calls;
        if (std.mem.eql(u8, str, "content_filter")) return .content_filter;
        if (std.mem.eql(u8, str, "tool")) return .tool;
        if (std.mem.eql(u8, str, "assistant")) return .assistant;
        if (std.mem.eql(u8, str, "awaiting_user")) return .awaiting_user;
        return null;
    }

    pub fn to_str(self: FinishReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .length => "length",
            .tool_calls => "tool_calls",
            .content_filter => "content_filter",
            .tool => "tool",
            .null => "null",
            .assistant => "assistant",
            .awaiting_user => "awaiting_user",
        };
    }
};

const JsonFunctionCall = struct {
    name: []const u8,
    arguments: []const u8,
};

const JsonToolCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: JsonFunctionCall,
};

const JsonMessage = struct {
    role: []const u8,
    content: ?[]const u8 = null,
    content_parts: ?[]const ChatContentPart = null,
    tool_calls: ?[]const JsonToolCall = null,
    tool_call_id: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("role");
        try stringify.write(self.role);
        if (self.content) |c| {
            try stringify.objectField("content");
            try stringify.write(c);
        } else if (self.content_parts) |parts| {
            try stringify.objectField("content");
            try stringify.write(parts);
        } else if (std.mem.eql(u8, self.role, "tool")) {
            // OpenAI requires `content` on a tool message: a dropped key becomes a null tool output once a gateway re-serializes the body.
            try stringify.objectField("content");
            try stringify.write("");
        }
        if (self.tool_calls) |tc| {
            try stringify.objectField("tool_calls");
            try stringify.write(tc);
        }
        if (self.tool_call_id) |id| {
            try stringify.objectField("tool_call_id");
            try stringify.write(id);
        }
        if (self.reasoning_content) |rc| {
            try stringify.objectField("reasoning_content");
            try stringify.write(rc);
        }
        try stringify.endObject();
    }
};

const JsonToolParameters = struct {
    properties: []const ToolProperty,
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

const JsonToolFunction = struct {
    name: []const u8,
    description: []const u8,
    parameters: JsonToolParameters,
};

const JsonTool = struct {
    type: []const u8,
    function: JsonToolFunction,
};

const JsonStreamOptions = struct {
    include_usage: bool,
};

const JsonRequest = struct {
    model: []const u8,
    messages: []const JsonMessage,
    temperature: f32,
    max_tokens: usize,
    stream: bool,
    tools: ?[]const JsonTool = null,
    tool_choice: ?[]const u8 = null,

    /// Optional end-user identifier.
    user: ?[]const u8 = null,

    /// OpenAI-style reasoning effort (o1 / o3 / GPT-5 / DeepSeek-R1).
    reasoning_effort: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("model");
        try stringify.write(self.model);
        try stringify.objectField("messages");
        try stringify.write(self.messages);
        try stringify.objectField("temperature");
        try stringify.write(self.temperature);
        try stringify.objectField("max_tokens");
        try stringify.write(self.max_tokens);
        if (self.stream) {
            try stringify.objectField("stream");
            try stringify.write(true);
            try stringify.objectField("stream_options");
            try stringify.write(.{ .include_usage = true });
        }
        if (self.tools) |t| {
            try stringify.objectField("tools");
            try stringify.write(t);
            try stringify.objectField("tool_choice");
            try stringify.write(self.tool_choice.?);
        }
        if (self.user) |u| {
            if (u.len > 0) {
                try stringify.objectField("user");
                try stringify.write(u);
            }
        }
        // reasoning_effort: only emitted when non-null AND non-empty.
        if (self.reasoning_effort) |re| {
            if (re.len > 0) {
                try stringify.objectField("reasoning_effort");
                try stringify.write(re);
            }
        }
        try stringify.endObject();
    }
};

const AnthropicContentBlock = struct {
    text: ?[]const u8 = null,
    tool_use: ?AnthropicToolUse = null,
    tool_result: ?AnthropicToolResult = null,
    /// Anthropic vision image source.
    image: ?AnthropicImage = null,
    video: ?AnthropicVideo = null,
    /// Anthropic document source — a PDF the model reads as a file.
    document: ?AnthropicDocument = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        if (self.text) |t| {
            try stringify.objectField("type");
            try stringify.write("text");
            try stringify.objectField("text");
            try stringify.write(t);
        } else if (self.tool_use) |tu| {
            try stringify.objectField("type");
            try stringify.write("tool_use");
            try stringify.objectField("id");
            try stringify.write(tu.id);
            try stringify.objectField("name");
            try stringify.write(tu.name);
            try stringify.objectField("input");
            try stringify.write(tu.input);
        } else if (self.tool_result) |tr| {
            try stringify.objectField("type");
            try stringify.write("tool_result");
            try stringify.objectField("tool_use_id");
            try stringify.write(tr.tool_use_id);
            try stringify.objectField("content");
            try stringify.write(tr.content);
        } else if (self.image) |img| {
            try stringify.objectField("type");
            try stringify.write("image");
            try stringify.objectField("source");
            try img.jsonStringify(stringify);
        } else if (self.video) |vid| {
            try stringify.objectField("type");
            try stringify.write("video");
            try stringify.objectField("source");
            try vid.jsonStringify(stringify);
        } else if (self.document) |doc| {
            try stringify.objectField("type");
            try stringify.write("document");
            try stringify.objectField("source");
            try doc.jsonStringify(stringify);
        }
        try stringify.endObject();
    }
};

const AnthropicImage = struct {
    /// Either "url" (for an `https://` URL or a `data:` URL) or "base64" (for a broken-out `media_type` + `data` payload).
    source_type: []const u8,
    /// For `source_type = "url"`, the full URL or `data:` URI.
    url_or_data: []const u8,
    /// Only populated when `source_type = "base64"`, e.g. "image/png".
    media_type: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.source_type);
        if (std.mem.eql(u8, self.source_type, "base64")) {
            try stringify.objectField("media_type");
            try stringify.write(self.media_type orelse "image/png");
            try stringify.objectField("data");
            try stringify.write(self.url_or_data);
        } else {
            try stringify.objectField("url");
            try stringify.write(self.url_or_data);
        }
        try stringify.endObject();
    }
};

/// Anthropic video source.
const AnthropicVideo = struct {
    source_type: []const u8,
    url_or_data: []const u8,
    media_type: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.source_type);
        if (std.mem.eql(u8, self.source_type, "base64")) {
            try stringify.objectField("media_type");
            try stringify.write(self.media_type orelse "video/mp4");
            try stringify.objectField("data");
            try stringify.write(self.url_or_data);
        } else {
            try stringify.objectField("url");
            try stringify.write(self.url_or_data);
        }
        try stringify.endObject();
    }
};

const AnthropicToolUse = struct {
    id: []const u8,
    name: []const u8,
    input: std.json.Value,
};

/// Anthropic's `tool_result.content`: a plain string, or an array of blocks (text + images) when the tool attached a picture.
const AnthropicToolResultContent = union(enum) {
    text: []const u8,
    blocks: []const AnthropicContentBlock,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        switch (self) {
            .text => |t| try stringify.write(t),
            .blocks => |b| try stringify.write(b),
        }
    }
};

const AnthropicToolResult = struct {
    tool_use_id: []const u8,
    content: AnthropicToolResultContent,
};

const AnthropicMessageContent = union(enum) {
    single: struct {
        text: []const u8 = "",
    },
    array: []const AnthropicContentBlock,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        switch (self) {
            .single => |s| try stringify.write(s.text),
            .array => |arr| try stringify.write(arr),
        }
    }
};

const AnthropicMessage = struct {
    role: []const u8,
    content: AnthropicMessageContent,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("role");
        try stringify.write(self.role);
        try stringify.objectField("content");
        try stringify.write(self.content);
        try stringify.endObject();
    }
};

const AnthropicThinking = struct {
    /// "enabled" (with budget_tokens) or "adaptive" (Anthropic picks its own budget — recommended for Sonnet 4.5+).
    type: []const u8,
    /// Required only when `type == "enabled"`.
    budget_tokens: ?usize = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.type);
        if (self.budget_tokens) |bt| {
            try stringify.objectField("budget_tokens");
            try stringify.write(bt);
        }
        try stringify.endObject();
    }
};

const AnthropicToolInputSchema = struct {
    properties: []const ToolProperty,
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

const AnthropicTool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: AnthropicToolInputSchema,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("name");
        try stringify.write(self.name);
        try stringify.objectField("description");
        try stringify.write(self.description);
        try stringify.objectField("input_schema");
        try stringify.write(self.input_schema);
        try stringify.endObject();
    }
};

/// Anthropic `metadata` block.
const AnthropicMetadata = struct {
    user_id: []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("user_id");
        try stringify.write(self.user_id);
        try stringify.endObject();
    }
};

const AnthropicRequest = struct {
    model: []const u8,
    messages: []const AnthropicMessage,
    max_tokens: usize,
    stream: bool,
    tools: ?[]const AnthropicTool = null,
    thinking: ?AnthropicThinking = null,
    temperature: ?f32 = null,
    /// Top-level system prompt.
    system: ?[]const u8 = null,

    /// Optional metadata block.
    metadata: ?AnthropicMetadata = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("model");
        try stringify.write(self.model);
        // Anthropic accepts `system` as a plain string or as an array of content blocks; a string is sufficient for the `role == .system` join the builder does today.
        if (self.system) |s| {
            try stringify.objectField("system");
            try stringify.write(s);
        }
        try stringify.objectField("messages");
        try stringify.write(self.messages);
        try stringify.objectField("max_tokens");
        try stringify.write(self.max_tokens);
        if (self.temperature) |t| {
            try stringify.objectField("temperature");
            try stringify.write(t);
        }
        if (self.thinking) |th| {
            try stringify.objectField("thinking");
            try stringify.write(th);
        }
        if (self.tools) |t| {
            try stringify.objectField("tools");
            try stringify.write(t);
        }
        if (self.stream) {
            try stringify.objectField("stream");
            try stringify.write(true);
            // NOTE: do NOT emit `stream_options` here.
        }
        if (self.metadata) |m| {
            try stringify.objectField("metadata");
            try stringify.write(m);
        }
        try stringify.endObject();
    }
};

/// --- OpenAI Responses API (url_style = "openai-response") -----------------
const ResponsesInputContent = struct {
    /// "input_text" | "input_image" | "input_video" | "input_file"
    content_type: []const u8,
    text: ?[]const u8 = null,
    image_url: ?[]const u8 = null,
    video_url: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    file_data: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.content_type);
        if (std.mem.eql(u8, self.content_type, "input_text")) {
            if (self.text) |t| {
                try stringify.objectField("text");
                try stringify.write(t);
            }
        } else if (std.mem.eql(u8, self.content_type, "input_image")) {
            if (self.image_url) |u| {
                try stringify.objectField("image_url");
                try stringify.write(u);
            }
            if (self.detail) |d| {
                try stringify.objectField("detail");
                try stringify.write(d);
            }
        } else if (std.mem.eql(u8, self.content_type, "input_video")) {
            if (self.video_url) |u| {
                try stringify.objectField("video_url");
                try stringify.write(u);
            }
        } else if (std.mem.eql(u8, self.content_type, "input_file")) {
            if (self.filename) |name| {
                try stringify.objectField("filename");
                try stringify.write(name);
            }
            if (self.file_data) |data| {
                try stringify.objectField("file_data");
                try stringify.write(data);
            }
        } else {
            if (self.text) |t| {
                try stringify.objectField("text");
                try stringify.write(t);
            }
        }
        try stringify.endObject();
    }
};

const ResponsesReasoningSummary = struct {
    type: []const u8 = "summary_text",
    text: []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.type);
        try stringify.objectField("text");
        try stringify.write(self.text);
        try stringify.endObject();
    }
};

const ResponsesInputItem = struct {
    /// "message" | "function_call" | "function_call_output" | "reasoning"
    item_type: []const u8,
    role: ?[]const u8 = null,
    content: ?[]const ResponsesInputContent = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    output: ?[]const u8 = null,
    id: ?[]const u8 = null,
    summary: ?[]const ResponsesReasoningSummary = null,
    encrypted_content: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.item_type);
        if (std.mem.eql(u8, self.item_type, "reasoning")) {
            if (self.id) |rid| {
                if (rid.len > 0) {
                    try stringify.objectField("id");
                    try stringify.write(rid);
                }
            }
            if (self.summary) |s| {
                try stringify.objectField("summary");
                try stringify.write(s);
            }
            if (self.encrypted_content) |ec| {
                if (ec.len > 0) {
                    try stringify.objectField("encrypted_content");
                    try stringify.write(ec);
                }
            }
        } else if (std.mem.eql(u8, self.item_type, "message")) {
            if (self.role) |r| {
                try stringify.objectField("role");
                try stringify.write(r);
            }
            if (self.content) |c| {
                try stringify.objectField("content");
                try stringify.write(c);
            }
        } else if (std.mem.eql(u8, self.item_type, "function_call")) {
            if (self.call_id) |cid| {
                try stringify.objectField("call_id");
                try stringify.write(cid);
            }
            if (self.name) |n| {
                try stringify.objectField("name");
                try stringify.write(n);
            }
            if (self.arguments) |a| {
                try stringify.objectField("arguments");
                try stringify.write(a);
            }
        } else if (std.mem.eql(u8, self.item_type, "function_call_output")) {
            if (self.call_id) |cid| {
                try stringify.objectField("call_id");
                try stringify.write(cid);
            }
            if (self.output) |o| {
                try stringify.objectField("output");
                try stringify.write(o);
            }
        }
        try stringify.endObject();
    }
};

const ResponsesToolParameters = struct {
    properties: []const ToolProperty,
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

const ResponsesTool = struct {
    type: []const u8 = "function",
    name: []const u8,
    description: []const u8,
    parameters: ResponsesToolParameters,
    strict: ?bool = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(self.type);
        try stringify.objectField("name");
        try stringify.write(self.name);
        try stringify.objectField("description");
        try stringify.write(self.description);
        try stringify.objectField("parameters");
        try stringify.write(self.parameters);
        if (self.strict) |s| {
            try stringify.objectField("strict");
            try stringify.write(s);
        }
        try stringify.endObject();
    }
};

const ResponsesReasoning = struct {
    effort: []const u8,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("effort");
        try stringify.write(self.effort);
        try stringify.endObject();
    }
};

const ResponsesRequest = struct {
    model: []const u8,
    input: []const ResponsesInputItem,
    instructions: ?[]const u8 = null,
    max_output_tokens: usize,
    stream: bool,
    temperature: ?f32 = null,
    reasoning: ?ResponsesReasoning = null,
    tools: ?[]const ResponsesTool = null,
    tool_choice: ?[]const u8 = null,
    store: bool = false,
    user: ?[]const u8 = null,

    pub fn jsonStringify(self: @This(), stringify: *std.json.Stringify) !void {
        try stringify.beginObject();
        try stringify.objectField("model");
        try stringify.write(self.model);
        if (self.instructions) |ins| {
            try stringify.objectField("instructions");
            try stringify.write(ins);
        }
        try stringify.objectField("input");
        try stringify.write(self.input);
        try stringify.objectField("max_output_tokens");
        try stringify.write(self.max_output_tokens);
        if (self.temperature) |t| {
            try stringify.objectField("temperature");
            try stringify.write(t);
        }
        if (self.reasoning) |r| {
            try stringify.objectField("reasoning");
            try stringify.write(r);
        }
        if (self.tools) |t| {
            try stringify.objectField("tools");
            try stringify.write(t);
            if (self.tool_choice) |tc| {
                try stringify.objectField("tool_choice");
                try stringify.write(tc);
            }
        }
        if (self.stream) {
            try stringify.objectField("stream");
            try stringify.write(true);
        }
        // store=false keeps the API stateless like chat/completions (no previous_response_id)
        try stringify.objectField("store");
        try stringify.write(self.store);
        if (self.user) |u| {
            if (u.len > 0) {
                try stringify.objectField("user");
                try stringify.write(u);
            }
        }
        try stringify.endObject();
    }
};

pub const AgentResponse = struct {
    choices: []Choice,
};

pub const Choice = struct {
    index: usize = 0,
    message: Message,
    finish_reason: ?FinishReason = null,
};

pub const Message = struct {
    role: []const u8 = "assistant",
    content: ?[]const u8 = null,
    tool_calls: ?[]ToolCall = null,
    reasoning_content: ?[]const u8 = null,
};

pub const Role = enum {
    system,
    user,
    assistant,
    tool,

    pub fn from_str(s: []const u8) ?Role {
        if (std.mem.eql(u8, s, "system")) return .system;
        if (std.mem.eql(u8, s, "user")) return .user;
        if (std.mem.eql(u8, s, "assistant")) return .assistant;
        if (std.mem.eql(u8, s, "tool")) return .tool;
        return null;
    }

    pub fn to_str(self: Role) []const u8 {
        return switch (self) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
    }
};

pub const AgentMessage = struct {
    /// DB primary key from `llm_history.id` (19-digit timestamp string).
    id: ?[]const u8 = null,
    role: Role,
    content: ?[]const u8,
    content_parts: ?[]const ContentPart = null,
    tool_calls: ?[]ToolCall = null,
    tool_call_id: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning_id: ?[]const u8 = null,
    reasoning_encrypted_content: ?[]const u8 = null,

    pub fn deinit(self: *const AgentMessage, allocator: std.mem.Allocator) void {
        if (self.id) |i| allocator.free(i);
        if (self.content) |c| allocator.free(c);
        if (self.content_parts) |parts| {
            for (parts) |part| {
                if (part.text) |t| allocator.free(t);
                if (part.image_url) |img| {
                    if (img.url) |u| allocator.free(u);
                    if (img.detail) |d| allocator.free(d);
                }
                if (part.video_url) |vid| {
                    if (vid.url) |u| allocator.free(u);
                }
                if (part.file) |f| {
                    allocator.free(f.filename);
                    allocator.free(f.mime);
                    allocator.free(f.b64);
                }
            }
            allocator.free(parts);
        }
        if (self.tool_call_id) |id| allocator.free(id);
        if (self.reasoning_content) |rc| allocator.free(rc);
        if (self.reasoning_id) |rid| allocator.free(rid);
        if (self.reasoning_encrypted_content) |rec| allocator.free(rec);
        if (self.tool_calls) |tc| {
            for (tc) |*tool_call| {
                allocator.free(tool_call.id);
                allocator.free(tool_call.function.name);
                allocator.free(tool_call.function.arguments);
            }
            allocator.free(tc);
        }
    }
};

pub const Usage = struct {
    prompt_tokens: usize = 0,
    completion_tokens: usize = 0,
    total_tokens: usize = 0,
    /// Tokens spent writing a cache entry, billed at ~1.25× the input rate.
    cache_creation_input_tokens: usize = 0,
    /// Tokens served from a provider cache on this call, for every wire style.
    cache_read_input_tokens: usize = 0,
};

/// The `usage` object as the wire declares it: one struct for all three styles, where a field a style omits stays null and unknown fields are dropped.
const WireUsage = struct {
    prompt_tokens: ?i64 = null,
    completion_tokens: ?i64 = null,
    total_tokens: ?i64 = null,
    input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    prompt_tokens_details: ?Details = null,
    input_tokens_details: ?Details = null,
    prompt_cache_hit_tokens: ?i64 = null,
    cached_tokens: ?i64 = null,

    const Details = struct { cached_tokens: ?i64 = null };

    /// A wrong-typed field costs the whole usage, never the chunk.
    fn fromValue(arena: std.mem.Allocator, value: json.Value) ?WireUsage {
        const options: json.ParseOptions = .{ .ignore_unknown_fields = true };
        return json.parseFromValueLeaky(WireUsage, arena, value, options) catch null;
    }

    /// The total is never derived from the parts: a provider that omits it reports 0, not an invented sum.
    fn toChatCompletionsUsage(self: WireUsage) Usage {
        return .{
            .prompt_tokens = count(self.prompt_tokens),
            .completion_tokens = count(self.completion_tokens),
            .total_tokens = count(self.total_tokens),
            .cache_read_input_tokens = self.cacheRead(),
        };
    }

    /// The total is its parts' sum when the provider leaves it out.
    fn toResponsesUsage(self: WireUsage) Usage {
        const prompt_count = self.input_tokens orelse self.prompt_tokens;
        const completion_count = self.output_tokens orelse self.completion_tokens;
        return .{
            .prompt_tokens = count(prompt_count),
            .completion_tokens = count(completion_count),
            .total_tokens = if (count(self.total_tokens) != 0)
                count(self.total_tokens)
            else
                count(prompt_count) + count(completion_count),
            .cache_read_input_tokens = self.cacheRead(),
        };
    }

    /// Whichever spelling the provider used; 0 when it reported none.
    fn cacheRead(self: WireUsage) u32 {
        const reported = [_]?i64{
            if (self.prompt_tokens_details) |details| details.cached_tokens else null,
            if (self.input_tokens_details) |details| details.cached_tokens else null,
            self.prompt_cache_hit_tokens,
            self.cached_tokens,
        };
        for (reported) |maybe| {
            const value = maybe orelse continue;
            if (value > 0) return count(value);
        }
        return 0;
    }

    fn count(maybe: ?i64) u32 {
        const value = maybe orelse return 0;
        if (value <= 0) return 0;
        if (value > std.math.maxInt(u32)) return std.math.maxInt(u32);
        return @intCast(value);
    }
};

/// One `chat.completion.chunk` SSE payload, declared so the parser maps fields instead of probing a Value tree.
const WireChatChunk = struct {
    /// Optional, never a defaulted slice: a provider that spells an empty list as `null` must not cost the chunk its body.
    choices: ?[]const WireChoice = null,
    usage: ?json.Value = null,

    const WireChoice = struct {
        finish_reason: ?[]const u8 = null,
        delta: ?WireMessage = null,
        message: ?WireMessage = null,
    };

    const WireMessage = struct {
        content: ?json.Value = null,
        reasoning_content: ?[]const u8 = null,
        /// DeepSeek sends `"tool_calls":null` on every content delta, and a failed parse here discards that delta's content with it.
        tool_calls: ?[]const WireToolCall = null,
    };

    const WireToolCall = struct {
        index: ?usize = null,
        id: ?[]const u8 = null,
        function: ?WireFunction = null,
    };

    const WireFunction = struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null };
};

/// Providers use "" and an absent field interchangeably, and neither may overwrite a real delta.
fn nonEmpty(maybe: ?[]const u8) ?[]const u8 {
    const text = maybe orelse return null;
    return if (text.len > 0) text else null;
}

pub const CliToolCall = struct {
    name: []const u8,
    arguments: []const u8,
    output: []const u8,
    status: []const u8,
};

pub const ToolCallDelta = struct {
    index: usize,
    id: ?[]const u8 = null,
    function_name: ?[]const u8 = null,
    function_arguments: ?[]const u8 = null,
};

pub const StreamChunk = struct {
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning_id: ?[]const u8 = null,
    reasoning_encrypted_content: ?[]const u8 = null,
    tool_calls_delta: ?[]const ToolCallDelta = null,
    finish_reason: ?FinishReason = null,
    usage: ?Usage = null,
    done: bool = false,
};

pub const StreamCallback = *const fn (ctx: ?*anyopaque, chunk: StreamChunk) void;

pub const StreamingAggregator = struct {
    allocator: std.mem.Allocator,
    content: std.ArrayList(u8),
    reasoning_content: std.ArrayList(u8),
    reasoning_id: ?[]const u8 = null,
    reasoning_encrypted_content: ?[]const u8 = null,
    finish_reason: ?FinishReason = null,
    usage: Usage = .{},

    // Per-LLM-tool-call intermediate buffer.
    tool_call_buffers: std.AutoHashMap(usize, struct {
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: std.ArrayList(u8),
    }),

    pub fn init(allocator: std.mem.Allocator) StreamingAggregator {
        return .{
            .allocator = allocator,
            .content = .empty,
            .reasoning_content = .empty,
            .tool_call_buffers = .init(allocator),
        };
    }

    /// NO-OP. Lifetime is arena-owned by the caller (see `CallResponse` doc).
    pub fn deinit(_: *StreamingAggregator) void {}

    pub fn process_chunk(self: *StreamingAggregator, chunk: StreamChunk) !void {
        if (chunk.done) return;

        if (chunk.content) |c| {
            try self.content.appendSlice(self.allocator, c);
        }
        if (chunk.reasoning_content) |rc| {
            // Terminal chunks (finish_reason or reasoning_id present) carry summary[] as fallback — only use if no delta reasoning arrived.
            const is_terminal = chunk.finish_reason != null or chunk.reasoning_id != null or chunk.reasoning_encrypted_content != null;
            if (is_terminal) {
                if (self.reasoning_content.items.len == 0 and rc.len > 0) {
                    try self.reasoning_content.appendSlice(self.allocator, rc);
                }
            } else {
                try self.reasoning_content.appendSlice(self.allocator, rc);
            }
        }

        if (chunk.tool_calls_delta) |deltas| {
            for (deltas) |delta| {
                const gop = try self.tool_call_buffers.getOrPut(delta.index);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .id = null,
                        .name = null,
                        .arguments = .empty,
                    };
                }
                if (delta.id) |id| {
                    if (gop.value_ptr.id) |old| self.allocator.free(old);
                    gop.value_ptr.id = try self.allocator.dupe(u8, id);
                }
                if (delta.function_name) |name| {
                    if (gop.value_ptr.name) |old| self.allocator.free(old);
                    gop.value_ptr.name = try self.allocator.dupe(u8, name);
                }
                if (delta.function_arguments) |args| {
                    try gop.value_ptr.arguments.appendSlice(self.allocator, args);
                }
            }
        }

        if (chunk.reasoning_id) |rid| {
            if (self.reasoning_id) |old| self.allocator.free(old);
            self.reasoning_id = try self.allocator.dupe(u8, rid);
        }
        if (chunk.reasoning_encrypted_content) |rec| {
            if (self.reasoning_encrypted_content) |old| self.allocator.free(old);
            self.reasoning_encrypted_content = try self.allocator.dupe(u8, rec);
        }

        if (chunk.finish_reason) |fr| {
            self.finish_reason = fr;
        }

        if (chunk.usage) |usage| {
            if (usage.total_tokens > 0) {
                self.usage = usage;
            }
        }
    }

    pub fn finalize(self: *StreamingAggregator) !CallResponse {
        var sorted_indices: std.ArrayList(usize) = .empty;
        defer sorted_indices.deinit(self.allocator);

        var iter = self.tool_call_buffers.iterator();
        while (iter.next()) |entry| {
            try sorted_indices.append(self.allocator, entry.key_ptr.*);
        }
        std.sort.pdq(usize, sorted_indices.items, {}, std.sort.asc(usize));

        // Allocate the final `[]ToolCall` slice ONCE on `self.allocator` (the caller's arena) and copy each inner slice header into it.
        var tool_calls_out: ?[]ToolCall = null;
        if (sorted_indices.items.len > 0) {
            const count = sorted_indices.items.len;
            const tool_call_slice = try self.allocator.alloc(ToolCall, count);
            var out_i: usize = 0;
            for (sorted_indices.items) |idx| {
                const buffer = self.tool_call_buffers.get(idx).?;
                if (buffer.id) |id| {
                    tool_call_slice[out_i] = .{
                        .id = id,
                        .function = .{
                            .name = if (buffer.name) |n| n else "",
                            .arguments = buffer.arguments.items,
                        },
                    };
                    out_i += 1;
                }
            }
            tool_calls_out = tool_call_slice[0..out_i];
        }

        var content_copy: ?[]const u8 = null;
        if (self.content.items.len > 0) {
            content_copy = try self.allocator.dupe(u8, std.mem.trim(u8, self.content.items, &std.ascii.whitespace));
        }

        var reasoning_copy: ?[]const u8 = null;
        if (self.reasoning_content.items.len > 0) {
            reasoning_copy = try self.allocator.dupe(u8, self.reasoning_content.items);
        }

        var reasoning_id_copy: ?[]const u8 = null;
        if (self.reasoning_id) |rid| {
            reasoning_id_copy = try self.allocator.dupe(u8, rid);
        }
        var reasoning_enc_copy: ?[]const u8 = null;
        if (self.reasoning_encrypted_content) |rec| {
            reasoning_enc_copy = try self.allocator.dupe(u8, rec);
        }

        return .{
            .allocator = self.allocator,
            .content = content_copy,
            .tool_calls = tool_calls_out,
            .finish_reason = self.finish_reason,
            .reasoning_content = reasoning_copy,
            .reasoning_id = reasoning_id_copy,
            .reasoning_encrypted_content = reasoning_enc_copy,
            .usage = self.usage,
        };
    }
};

pub const AgentCall = struct {
    tools: []const AgentTool,
    messages: []const AgentMessage,
    temperature: ?f32 = null,
    max_tokens: ?usize = null,
    /// Polled between SSE chunks so a caller can abort an in-flight turn.
    cancel_fn: ?*const fn () bool = null,
};

pub const HttpOptions = struct {
    /// Overall deadline for the entire streaming read (response head + body).
    read_timeout_ms: u32 = 900_000,
    /// Idle window: if no new bytes arrive for this long after readSliceShort returns, the stream is considered hung.
    idle_timeout_ms: u32 = 180_000,
    /// Buffer size for reading HTTP response body
    response_buffer_size: usize = 256 * 1024,
    /// Buffer size for HTTP headers
    header_buffer_size: usize = 16 * 1024,
};

pub const CallResponse = struct {
    allocator: std.mem.Allocator,
    content: ?[]const u8,
    tool_calls: ?[]ToolCall,
    finish_reason: ?FinishReason,
    reasoning_content: ?[]const u8 = null,
    reasoning_id: ?[]const u8 = null,
    reasoning_encrypted_content: ?[]const u8 = null,
    usage: Usage = .{},
    /// Steps a CLI backend ran with its OWN tools. pabrik never executes these; the workflow writes them into the transcript so the user can see what happened between …
    cli_tool_calls: ?[]CliToolCall = null,

    pub fn deinit(self: *const CallResponse) void {
        if (self.content) |c| self.allocator.free(c);
        if (self.cli_tool_calls) |calls| {
            for (calls) |call| {
                self.allocator.free(call.name);
                self.allocator.free(call.arguments);
                self.allocator.free(call.output);
                self.allocator.free(call.status);
            }
            self.allocator.free(calls);
        }
        if (self.reasoning_content) |rc| self.allocator.free(rc);
        if (self.reasoning_id) |rid| self.allocator.free(rid);
        if (self.reasoning_encrypted_content) |rec| self.allocator.free(rec);
        if (self.tool_calls) |tc| {
            for (tc) |*tool_call| {
                self.allocator.free(tool_call.id);
                self.allocator.free(tool_call.function.name);
                self.allocator.free(tool_call.function.arguments);
            }
            self.allocator.free(tc);
        }
    }
};

/// Writes the UrlStyle-specific auth headers for one streaming request into `out` and returns how many it wrote.
pub fn authHeaders(
    allocator: std.mem.Allocator,
    style: []const u8,
    api_key: []const u8,
    out: []custom_http_client.Header,
    auth_value: *?[]u8,
) !usize {
    if (!std.mem.eql(u8, style, "anthropic")) {
        const bearer = try std.mem.concat(allocator, u8, &.{ "Bearer ", api_key });
        auth_value.* = bearer;
        out[0] = .{ .name = "authorization", .value = bearer };
        return 1;
    }
    var n: usize = 0;
    out[n] = .{ .name = "anthropic-version", .value = "2023-06-01" };
    n += 1;
    if (api_key.len > 0) {
        out[n] = .{ .name = "x-api-key", .value = api_key };
        n += 1;
    }
    return n;
}

/// The Responses route that sits next to a chat/completions one: `.../v1/chat/completions` -> `.../v1/responses`.
pub fn responsesSiblingUrl(allocator: std.mem.Allocator, base_url: []const u8) ?[]u8 {
    const suffix = "/chat/completions";
    if (!std.mem.endsWith(u8, base_url, suffix)) return null;
    const prefix = std.mem.trimEnd(u8, base_url[0 .. base_url.len - suffix.len], "/");
    if (prefix.len == 0) return null;
    return std.fmt.allocPrint(allocator, "{s}/responses", .{prefix}) catch null;
}

/// Which (model, chat route) pairs this process has learned refuse tool results and need the Responses route instead.
const learned_route_capacity = 32;
var learned_routes_lock: std.Io.Mutex = .init;
var learned_routes: [learned_route_capacity]u64 = undefined;
var learned_routes_len: usize = 0;

fn routeKey(model: []const u8, base_url: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(model);
    hasher.update("\x00");
    hasher.update(base_url);
    return hasher.final();
}

/// Whether an earlier turn already learned that this model needs the Responses route.
fn isLearnedResponsesRoute(io: std.Io, model: []const u8, base_url: []const u8) bool {
    const key = routeKey(model, base_url);
    learned_routes_lock.lockUncancelable(io);
    defer learned_routes_lock.unlock(io);
    for (learned_routes[0..learned_routes_len]) |known| {
        if (known == key) return true;
    }
    return false;
}

/// Remember that this pair needs the Responses route, so the next turn skips the refusal instead of paying for it again.
fn learnResponsesRoute(io: std.Io, model: []const u8, base_url: []const u8) void {
    const key = routeKey(model, base_url);
    learned_routes_lock.lockUncancelable(io);
    defer learned_routes_lock.unlock(io);
    for (learned_routes[0..learned_routes_len]) |known| {
        if (known == key) return;
    }
    if (learned_routes_len == learned_route_capacity) return;
    learned_routes[learned_routes_len] = key;
    learned_routes_len += 1;
}

pub const Agent = struct {
    name: []const u8 = "",
    apiKey: []const u8 = "",
    baseUrl: []const u8 = "",
    model: []const u8 = "",
    temperature: f32 = 0.4,
    maxTokens: usize = 4096,
    client: custom_http_client.Client,
    io: std.Io,
    thinkingEnabled: bool = true,
    /// Anthropic-only: override for `thinking.budget_tokens`.
    thinkingBudgetTokens: ?u32 = null,
    /// Anthropic-only: when true AND `thinkingBudgetTokens` is null, `buildJsonAnthropicRequest` emits `thinking: {type: "adaptive"}` instead of the 50%-of-max …
    thinkingAdaptive: bool = false,
    /// OpenAI-style reasoning effort knob (o1 / o3 / GPT-5 / DeepSeek-R1).
    reasoningEffort: ?[]const u8 = null,
    allocator: std.mem.Allocator,
    httpOptions: HttpOptions = .{},
    UrlStyle: []const u8 = "openai",
    /// Which TRANSPORT this call uses: `"http"` (default) | `"claude-code"` | `"opencode"`.
    backend: []const u8 = "http",
    /// OpenCode CLI only: which of the CLI's own agents runs the turn (`--agent`).
    opencode_agent: ?[]const u8 = null,
    /// OpenCode CLI only: whether to pass `--auto`.
    opencode_auto: ?bool = null,
    /// OpenCode CLI only: the binary to execute. Empty = `opencode` on PATH.
    opencode_binary: []const u8 = "",
    /// OpenCode CLI only: the directory the CLI runs in, so its file tools operate on the session's project.
    opencode_cwd: []const u8 = "",
    userIdentifier: []const u8 = "AnakMagang",
    /// Stable per-conversation session id for OpenCode Go / Zen routing.
    sessionId: []const u8 = "",
    /// Most recent server/transporter error detail (e.g. the JSON error body the LLM provider returned for HTTP >=400, or a synthesized reason for mid-stream failures …
    last_error_message: ?[]const u8 = null,
    /// Set when this call switched itself to the provider's Responses route; owned by the Agent.
    fallback_url: ?[]u8 = null,
    /// The route the caller configured, before any fallback rewrote `baseUrl`.
    origin_base_url: []const u8 = "",
    /// Where this agent's diagnostics go. The default drops them: this package has no opinion about logging.
    log_sink: ?LogSink = null,

    /// Anthropic-only: cached input_tokens from the `message_start` event.
    _anthropic_input_tokens: u32 = 0,
    /// Anthropic-only: guard so the cached input_tokens are sent exactly once per call (on the first delta).
    _anthropic_usage_emitted: bool = false,
    /// Anthropic-only: cached `cache_read_input_tokens` from message_start.
    _anthropic_cache_read_tokens: u32 = 0,
    /// Anthropic-only: cached `cache_creation_input_tokens` from message_start.
    _anthropic_cache_creation_tokens: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Agent {
        return Agent{
            .allocator = allocator,
            .io = io,
            .client = custom_http_client.Client.init(allocator),
        };
    }

    pub fn init_with_options(allocator: std.mem.Allocator, io: std.Io, options: HttpOptions) Agent {
        return Agent{
            .allocator = allocator,
            .io = io,
            .client = custom_http_client.Client.init(allocator),
            .httpOptions = options,
        };
    }

    pub fn log_msg(self: Agent, level: LogLevel, message: []const u8) void {
        const sink = self.log_sink orelse return;
        sink.log(sink.ctx, level, message);
    }

    pub fn log_fmt(self: Agent, comptime level: LogLevel, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        self.log_msg(level, msg);
    }

    pub fn log_error(self: Agent, operation: []const u8, err: anyerror, detail: ?[]const u8) void {
        if (detail) |d| {
            self.log_fmt(.err, "{s} failed: {s} - {s}", .{ operation, @errorName(err), d });
        } else {
            self.log_fmt(.err, "{s} failed: {s}", .{ operation, @errorName(err) });
        }
    }

    pub fn log_api_error(self: Agent, operation: []const u8, err: anyerror, body: []const u8) void {
        const max_body_len = 500;
        const truncated = body.len > max_body_len;
        const body_to_log = if (truncated) body[0..max_body_len] else body;
        if (truncated) {
            self.log_fmt(.err, "{s} failed: {s}\nResponse (truncated): {s}...", .{ operation, @errorName(err), body_to_log });
        } else {
            self.log_fmt(.err, "{s} failed: {s}\nResponse: {s}", .{ operation, @errorName(err), body_to_log });
        }
    }

    pub fn log_request(self: Agent, method: []const u8, url: []const u8, body_len: usize) void {
        self.log_fmt(.debug, "HTTP {s} {s} (body: {} bytes)", .{ method, url, body_len });
    }

    pub fn buildJsonAnthropicRequest(self: Agent, params: AgentCall, stream: bool) ![]u8 {
        const allocator = self.allocator;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var total_content_size: usize = 0;
        for (params.messages) |msg| {
            if (msg.content) |c| total_content_size += c.len;
        }
        const json_messages = try arena_alloc.alloc(AnthropicMessage, params.messages.len);
        // `params.messages` may contain entries with `role == .system`.
        var json_message_count: usize = 0;
        var system_text: std.ArrayList(u8) = .empty;
        for (params.messages) |msg| {
            if (msg.role == .system) {
                if (msg.content) |c| {
                    if (system_text.items.len > 0) {
                        try system_text.appendSlice(arena_alloc, "\n\n");
                    }
                    try system_text.appendSlice(arena_alloc, c);
                }
                continue; // skip — already joined into top-level "system"
            }
            if (msg.role == .assistant and msg.tool_calls != null) {
                var content_blocks: []AnthropicContentBlock = &.{};
                // NOTE: content_blocks is stored into json_messages[json_message_count].content below and must stay alive until the whole request has been serialized by

                if (msg.reasoning_content) |rc| {
                    content_blocks = try arena_alloc.realloc(content_blocks, content_blocks.len + 1);
                    // CRITICAL: explicitly set ALL three optional fields.
                    content_blocks[content_blocks.len - 1] = .{
                        .text = rc,
                        .tool_use = null,
                        .tool_result = null,
                    };
                }

                for (msg.tool_calls.?) |tc| {
                    const input_value = blk: {
                        const parsed = std.json.parseFromSlice(std.json.Value, arena_alloc, tc.function.arguments, .{}) catch {
                            break :blk std.json.Value{ .null = {} };
                        };
                        break :blk parsed.value;
                    };
                    content_blocks = try arena_alloc.realloc(content_blocks, content_blocks.len + 1);
                    content_blocks[content_blocks.len - 1] = .{
                        .text = null,
                        .tool_use = .{
                            .id = tc.id,
                            .name = tc.function.name,
                            .input = input_value,
                        },
                        .tool_result = null,
                    };
                }

                json_messages[json_message_count] = .{
                    .role = "assistant",
                    .content = .{ .array = content_blocks },
                };
            } else if (msg.role == .tool) {
                const tool_text = toolResultString(arena_alloc, msg);
                // A tool's image belongs INSIDE its tool_result block on Anthropic (a bare image block in a following user message is not tied to the call); the text stays the first block.
                var tool_blocks: []AnthropicContentBlock = &.{};
                var has_image = false;
                if (msg.content_parts) |parts| {
                    for (parts) |part| {
                        if (part.image_url != null) {
                            has_image = true;
                            break;
                        }
                    }
                }
                if (has_image) {
                    tool_blocks = try arena_alloc.alloc(AnthropicContentBlock, 1);
                    tool_blocks[0] = .{
                        .text = tool_text,
                        .tool_use = null,
                        .tool_result = null,
                    };
                    for (msg.content_parts.?) |part| {
                        const img = part.image_url orelse continue;
                        const url_str = img.url orelse continue;
                        tool_blocks = try arena_alloc.realloc(tool_blocks, tool_blocks.len + 1);
                        if (image.splitDataUrl(url_str)) |split| {
                            tool_blocks[tool_blocks.len - 1] = .{
                                .text = null,
                                .tool_use = null,
                                .tool_result = null,
                                .image = .{
                                    .source_type = "base64",
                                    .url_or_data = split.payload,
                                    .media_type = split.mime,
                                },
                            };
                        } else {
                            tool_blocks[tool_blocks.len - 1] = .{
                                .text = null,
                                .tool_use = null,
                                .tool_result = null,
                                .image = .{
                                    .source_type = "url",
                                    .url_or_data = url_str,
                                    .media_type = null,
                                },
                            };
                        }
                    }
                }
                const tool_content = try arena_alloc.alloc(AnthropicContentBlock, 1);
                tool_content[0] = .{
                    .text = null,
                    .tool_use = null,
                    .tool_result = .{
                        .tool_use_id = msg.tool_call_id orelse "",
                        .content = if (has_image) AnthropicToolResultContent{ .blocks = tool_blocks } else AnthropicToolResultContent{ .text = tool_text },
                    },
                };
                json_messages[json_message_count] = .{
                    .role = "user",
                    .content = .{ .array = tool_content },
                };
            } else {
                // User messages (or any role whose `content_parts` carries multimodal content, e.g. an attached image).
                const parts = msg.content_parts;
                const has_parts = parts != null and parts.?.len > 0;
                if (has_parts) {
                    var non_assistant_blocks: []AnthropicContentBlock = &.{};
                    // Contents live until `defer arena.deinit()` (top of fn) — same lifetime as the assistant branch's blocks.
                    const part_count = parts.?.len;
                    non_assistant_blocks = try arena_alloc.alloc(
                        AnthropicContentBlock,
                        part_count,
                    );
                    for (parts.?, 0..) |part, j| {
                        // CRITICAL: explicitly set ALL optional fields (see comment above about 0xAA arena poison → SEGV).
                        non_assistant_blocks[j] = .{
                            .text = null,
                            .tool_use = null,
                            .tool_result = null,
                            .image = null,
                            .video = null,
                            .document = null,
                        };
                        if (part.image_url) |img| {
                            const url_str = img.url orelse "";
                            non_assistant_blocks[j].image = .{
                                .source_type = "url",
                                .url_or_data = url_str,
                                .media_type = null,
                            };
                        } else if (part.video_url) |vid| {
                            const url_str = vid.url orelse "";
                            if (url_str.len == 0) return error.UnsupportedVideoModel;
                            const mime = videoMimeFromDataUrl(url_str);
                            if (mime) |m| {
                                if (!isSupportedVideoMime(m)) return error.UnsupportedVideoModel;
                            }
                            non_assistant_blocks[j].video = .{
                                .source_type = "url",
                                .url_or_data = url_str,
                                .media_type = null,
                            };
                        } else if (part.file) |f| {
                            const kind = file_attachments.classify(f.filename, f.mime);
                            if (!file_attachments.styleCarriesFile("anthropic", kind)) {
                                return error.UnsupportedFileType;
                            }
                            non_assistant_blocks[j].document = .{
                                .media_type = f.mime,
                                .data = f.b64,
                            };
                        } else if (part.text) |t| {
                            non_assistant_blocks[j].text = t;
                        } else {
                            // Hard error: never silently drop an unknown part (locked 2026-09-18).
                            return error.UnsupportedContentPart;
                        }
                    }
                    json_messages[json_message_count] = .{
                        .role = msg.role.to_str(),
                        .content = .{ .array = non_assistant_blocks },
                    };
                } else {
                    json_messages[json_message_count] = .{
                        .role = msg.role.to_str(),
                        .content = .{ .single = .{ .text = msg.content orelse "" } },
                    };
                }
            }
            json_message_count += 1;
        }

        var json_tools: ?[]AnthropicTool = null;
        if (params.tools.len > 0) {
            const tool_slice = try arena_alloc.alloc(AnthropicTool, params.tools.len);
            for (params.tools, 0..) |tool, i| {
                const props = tool.function.parameters.properties;
                const json_props = try arena_alloc.alloc(ToolProperty, props.len);
                for (props, 0..) |prop, j| {
                    json_props[j] = prop;
                }
                tool_slice[i] = .{
                    .name = tool.function.name,
                    .description = tool.function.description,
                    .input_schema = .{
                        .properties = json_props,
                        .required = tool.function.parameters.required,
                    },
                };
            }
            json_tools = tool_slice;
        }

        const resolved_max_tokens: usize = params.max_tokens orelse self.maxTokens;

        // Anthropic requires `budget_tokens` to be >= 1024 AND strictly less than `max_tokens`.
        const thinking_on: bool = blk: {
            if (!self.thinkingEnabled) break :blk false;
            if (resolved_max_tokens < 1025) {
                self.log_fmt(.warn, "buildJsonAnthropicRequest: thinkingEnabled=true but max_tokens={d} (<1025) — Anthropic requires budget_tokens >= 1024 AND < max_tokens, so thinking is forced off for this request. Raise max_tokens to >=1025 to re-enable.", .{resolved_max_tokens});
                break :blk false;
            }
            break :blk true;
        };

        const thinking_budget: ?usize = blk: {
            if (!thinking_on) break :blk null;
            // Three sources, in priority order (plan 2026-08-23-model-thinking): 1.
            if (self.thinkingBudgetTokens) |explicit| {
                const floor_constrained: usize = if (explicit < 1024) 1024 else explicit;
                const ceiling: usize = resolved_max_tokens -| 1;
                break :blk if (floor_constrained < ceiling) floor_constrained else ceiling;
            }
            if (self.thinkingAdaptive) {
                break :blk null;
            }
            const half = resolved_max_tokens / 2;
            const floor_constrained: usize = if (half < 1024) 1024 else half;
            const ceiling: usize = resolved_max_tokens -| 1;
            break :blk if (floor_constrained < ceiling) floor_constrained else ceiling;
        };

        // Anthropic requires `temperature` to be omitted (or exactly 1) when `thinking.type == "enabled"`.
        if (thinking_on) {
            if (params.temperature) |t| {
                if (t != 1.0) {}
            }
        }

        const thinking_value: ?AnthropicThinking = blk: {
            if (!thinking_on) break :blk null;
            if (thinking_budget) |bt| break :blk .{ .type = "enabled", .budget_tokens = bt };
            // Adaptive mode — Anthropic picks the budget itself.
            break :blk .{ .type = "adaptive" };
        };

        const json_request = AnthropicRequest{
            .model = self.model,
            .messages = json_messages[0..json_message_count],
            .max_tokens = resolved_max_tokens,
            .stream = stream,
            .tools = json_tools,
            .thinking = thinking_value,
            .temperature = if (thinking_on) null else params.temperature,
            .system = if (system_text.items.len > 0) system_text.items else null,
            .metadata = if (self.userIdentifier.len > 0)
                .{ .user_id = self.userIdentifier }
            else
                null,
        };

        var aw: std.Io.Writer.Allocating = .init(allocator);
        try aw.writer.print("{f}", .{std.json.fmt(json_request, .{})});
        return aw.toOwnedSlice();
    }

    /// A tool result as one string (chat/completions requires a string; a gateway's Responses translation rejects anything else).
    fn toolResultString(alloc: std.mem.Allocator, msg: AgentMessage) []const u8 {
        if (msg.content) |c| return c;
        const parts = msg.content_parts orelse return "";
        var out: std.ArrayList(u8) = .empty;
        for (parts) |part| {
            const text = part.text orelse continue;
            if (text.len == 0) continue;
            if (out.items.len > 0) out.appendSlice(alloc, "\n") catch {};
            out.appendSlice(alloc, text) catch {};
        }
        return out.toOwnedSlice(alloc) catch "";
    }

    /// Make a tool result valid UTF-8 and bounded: a strict upstream type-checks it field by field (`function_call_output.output`).
    fn boundedToolOutput(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
        const clean = sanitize.sanitizeUtf8(alloc, raw) catch raw;
        const max_len: usize = 20_000;
        if (clean.len <= max_len) return clean;
        var keep: usize = max_len;
        // Back off to a UTF-8 start byte: `clean` is valid UTF-8 here, so one is always found.
        while (keep > 0 and clean[keep] & 0xC0 == 0x80) keep -= 1;
        const dropped = clean.len - keep;
        const suffix = std.fmt.allocPrint(alloc, "\n...[truncated {d} of {d} bytes]", .{ dropped, clean.len }) catch "";
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ clean[0..keep], suffix }) catch clean[0..keep];
    }

    pub fn buildJsonOpenAIRequest(self: Agent, params: AgentCall, stream: bool) ![]u8 {
        const allocator = self.allocator;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var total_content_size: usize = 0;
        for (params.messages) |msg| {
            if (msg.content) |c| total_content_size += c.len;
            if (msg.reasoning_content) |rc| total_content_size += rc.len;
        }
        var total_props: usize = 0;
        for (params.tools) |tool| {
            total_props += tool.function.parameters.properties.len;
        }
        // Reasoning-echo backfill (task_1789091513563_0): DeepSeek-style providers in thinking mode REQUIRE every assistant message to carry `reasoning_content` ("must …
        const history_has_reasoning = blk: {
            for (params.messages) |m| {
                if (m.reasoning_content != null) break :blk true;
            }
            break :blk false;
        };
        const backfill_empty_reasoning = self.thinkingEnabled or history_has_reasoning;

        // A tool's images cannot ride on the `tool` role (OpenAI accepts text there), so each tool message with a picture also emits a user message right after it carrying only the image parts.
        var extra_image_messages: usize = 0;
        for (params.messages) |msg| {
            if (msg.role != .tool) continue;
            const parts = msg.content_parts orelse continue;
            for (parts) |part| {
                if (part.image_url != null) {
                    extra_image_messages += 1;
                    break;
                }
            }
        }
        const json_messages = try arena_alloc.alloc(JsonMessage, params.messages.len + extra_image_messages);
        var json_message_count: usize = 0;
        for (params.messages) |msg| {
            var json_tool_calls: ?[]JsonToolCall = null;
            if (msg.tool_calls) |tcs| {
                const tc_slice = try arena_alloc.alloc(JsonToolCall, tcs.len);
                for (tcs, 0..) |tc, j| {
                    // Repair before falling back to "{}": a Windows path written with raw backslashes is invalid JSON, and substituting "{}" here would both hide that and echo
                    const normalized_args = blk: {
                        const raw = tc.function.arguments;
                        if (raw.len == 0) break :blk "{}";
                        const repaired = args_repair.repairToolCallArguments(arena_alloc, raw) catch break :blk "{}";
                        break :blk if (repaired) |r| r.slice() else "{}";
                    };
                    tc_slice[j] = .{
                        .id = tc.id,
                        .type = tc.type,
                        .function = .{
                            .name = tc.function.name,
                            .arguments = normalized_args,
                        },
                    };
                }
                json_tool_calls = tc_slice;
            }

            const is_tool_result = msg.role == .tool;
            var json_content_parts: ?[]const ChatContentPart = null;
            if (!is_tool_result) {
                if (msg.content_parts) |parts| {
                    const parts_copy = try arena_alloc.alloc(ChatContentPart, parts.len);
                    for (parts, 0..) |part, j| {
                        parts_copy[j] = .{
                            .part_type = part.part_type,
                            .text = part.text,
                            .image_url = part.image_url,
                            .video_url = part.video_url,
                            .file = if (part.file) |f| try chatFilePart(arena_alloc, f) else null,
                        };
                    }
                    json_content_parts = parts_copy;
                }
            }

            json_messages[json_message_count] = .{
                .role = msg.role.to_str(),
                .content = if (is_tool_result) boundedToolOutput(arena_alloc, toolResultString(arena_alloc, msg)) else msg.content,
                .content_parts = json_content_parts,
                .tool_calls = json_tool_calls,
                .tool_call_id = msg.tool_call_id,
                // See backfill comment above: null → "" for assistant messages in thinking conversations (satisfies the provider's echo validator); null stays null otherwise so
                .reasoning_content = msg.reasoning_content orelse (if (backfill_empty_reasoning and msg.role == .assistant) "" else null),
            };
            json_message_count += 1;

            // The picture travels in the next user message, image-only.
            if (is_tool_result) {
                if (msg.content_parts) |parts| {
                    var image_count: usize = 0;
                    for (parts) |part| {
                        if (part.image_url != null) image_count += 1;
                    }
                    if (image_count > 0) {
                        const image_parts = try arena_alloc.alloc(ChatContentPart, image_count);
                        var k: usize = 0;
                        for (parts) |part| {
                            const img = part.image_url orelse continue;
                            image_parts[k] = .{
                                .part_type = "image_url",
                                .image_url = img,
                            };
                            k += 1;
                        }
                        json_messages[json_message_count] = .{
                            .role = "user",
                            .content_parts = image_parts,
                        };
                        json_message_count += 1;
                    }
                }
            }
        }

        var json_tools: ?[]JsonTool = null;
        if (params.tools.len > 0) {
            const tool_slice = try arena_alloc.alloc(JsonTool, params.tools.len);
            for (params.tools, 0..) |tool, i| {
                const props = tool.function.parameters.properties;
                const json_props = try arena_alloc.alloc(ToolProperty, props.len);
                for (props, 0..) |prop, j| {
                    json_props[j] = prop;
                }
                tool_slice[i] = .{
                    .type = tool.type,
                    .function = .{
                        .name = tool.function.name,
                        .description = tool.function.description,
                        .parameters = .{
                            .properties = json_props,
                            .required = tool.function.parameters.required,
                        },
                    },
                };
            }
            json_tools = tool_slice;
        }

        const json_request = JsonRequest{
            .model = self.model,
            .messages = json_messages[0..json_message_count],
            .temperature = params.temperature orelse self.temperature,
            .max_tokens = params.max_tokens orelse self.maxTokens,
            .stream = stream,
            .tools = json_tools,
            .tool_choice = if (json_tools != null) "auto" else null,
            .user = if (self.userIdentifier.len > 0) self.userIdentifier else null,
            // OpenAI reasoning effort (plan 2026-08-23-model-thinking).
            .reasoning_effort = self.reasoningEffort,
        };

        var aw: std.Io.Writer.Allocating = .init(allocator);
        try aw.writer.print("{f}", .{std.json.fmt(json_request, .{})});
        return aw.toOwnedSlice();
    }

    /// Build JSON body for OpenAI Responses API (`url_style = "openai-response"`).
    pub fn buildJsonResponsesRequest(self: Agent, params: AgentCall, stream: bool) ![]u8 {
        const allocator = self.allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var total_content_size: usize = 0;
        for (params.messages) |msg| {
            if (msg.content) |c| total_content_size += c.len;
            if (msg.reasoning_content) |rc| total_content_size += rc.len;
        }
        // Join system messages into top-level `instructions`.
        var instructions_buf: std.ArrayList(u8) = .empty;
        for (params.messages) |msg| {
            if (msg.role == .system) {
                if (msg.content) |c| {
                    if (instructions_buf.items.len > 0) try instructions_buf.appendSlice(arena_alloc, "\n\n");
                    try instructions_buf.appendSlice(arena_alloc, c);
                }
            }
        }
        const instructions: ?[]const u8 = if (instructions_buf.items.len > 0) instructions_buf.items else null;

        // Build heterogeneous `input` array.
        var total_tool_calls: usize = 0;
        for (params.messages) |msg| {
            if (msg.tool_calls) |tcs| total_tool_calls += tcs.len;
        }
        const max_input_len = params.messages.len * 2 + total_tool_calls;
        var input_items = try arena_alloc.alloc(ResponsesInputItem, max_input_len);
        var input_count: usize = 0;

        for (params.messages) |msg| {
            if (msg.role == .system) continue; // already in `instructions` (§6)
            if (msg.role == .user) {
                // Build content array from content_parts or plain text.
                const parts = msg.content_parts;
                const has_parts = parts != null and parts.?.len > 0;
                if (has_parts) {
                    const part_count = parts.?.len;
                    var contents = try arena_alloc.alloc(ResponsesInputContent, part_count);
                    for (parts.?, 0..) |part, j| {
                        if (part.image_url) |img| {
                            contents[j] = .{
                                .content_type = "input_image",
                                .image_url = img.url orelse "",
                                .detail = img.detail orelse "auto",
                            };
                        } else if (part.video_url) |vid| {
                            const url_str = vid.url orelse "";
                            if (url_str.len == 0) return error.UnsupportedVideoModel;
                            const mime = videoMimeFromDataUrl(url_str);
                            if (mime) |m| {
                                if (!isSupportedVideoMime(m)) return error.UnsupportedVideoModel;
                            }
                            contents[j] = .{
                                .content_type = "input_video",
                                .video_url = url_str,
                            };
                        } else if (part.file) |f| {
                            const kind = file_attachments.classify(f.filename, f.mime);
                            if (!file_attachments.styleCarriesFile("openai-response", kind)) {
                                return error.UnsupportedFileType;
                            }
                            contents[j] = .{
                                .content_type = "input_file",
                                .filename = f.filename,
                                .file_data = try f.dataUrl(arena_alloc),
                            };
                        } else if (part.text) |t| {
                            contents[j] = .{ .content_type = "input_text", .text = t };
                        } else {
                            return error.UnsupportedContentPart;
                        }
                    }
                    input_items[input_count] = .{
                        .item_type = "message",
                        .role = "user",
                        .content = contents,
                    };
                } else {
                    var contents = try arena_alloc.alloc(ResponsesInputContent, 1);
                    contents[0] = .{ .content_type = "input_text", .text = msg.content orelse "" };
                    input_items[input_count] = .{
                        .item_type = "message",
                        .role = "user",
                        .content = contents,
                    };
                }
                input_count += 1;
            } else if (msg.role == .assistant) {
                // Responses reasoning is a separate top-level `type:"reasoning"` item, NOT merged into the assistant `type:"message"` content.
                const has_tool_calls = msg.tool_calls != null and msg.tool_calls.?.len > 0;
                const c = msg.content;
                const rc = msg.reasoning_content;
                const has_c = c != null and c.?.len > 0;
                const has_rc = rc != null and rc.?.len > 0;
                const has_rid = msg.reasoning_id != null and msg.reasoning_id.?.len > 0;
                const has_enc = msg.reasoning_encrypted_content != null and msg.reasoning_encrypted_content.?.len > 0;
                const has_reasoning = has_rc or has_rid or has_enc;
                if (has_reasoning) {
                    // Provider (Console Go → upstream) requires `summary` to be present on every `type:"reasoning"` item.
                    var summary: ?[]const ResponsesReasoningSummary = null;
                    if (has_rc) {
                        var s = try arena_alloc.alloc(ResponsesReasoningSummary, 1);
                        s[0] = .{ .text = rc.? };
                        summary = s;
                    } else {
                        summary = try arena_alloc.alloc(ResponsesReasoningSummary, 0);
                    }
                    input_items[input_count] = .{
                        .item_type = "reasoning",
                        .id = msg.reasoning_id,
                        .summary = summary,
                        .encrypted_content = msg.reasoning_encrypted_content,
                    };
                    input_count += 1;
                }
                if (has_c) {
                    var contents = try arena_alloc.alloc(ResponsesInputContent, 1);
                    contents[0] = .{ .content_type = "output_text", .text = c.? };
                    input_items[input_count] = .{
                        .item_type = "message",
                        .role = "assistant",
                        .content = contents,
                    };
                    input_count += 1;
                } else if (!has_reasoning and !has_tool_calls) {
                    // Empty assistant message without tools/reasoning — still emit empty message to preserve turn.
                    var contents = try arena_alloc.alloc(ResponsesInputContent, 1);
                    contents[0] = .{ .content_type = "output_text", .text = "" };
                    input_items[input_count] = .{
                        .item_type = "message",
                        .role = "assistant",
                        .content = contents,
                    };
                    input_count += 1;
                }
                if (has_tool_calls) {
                    for (msg.tool_calls.?) |tc| {
                        input_items[input_count] = .{
                            .item_type = "function_call",
                            .call_id = tc.id,
                            .name = tc.function.name,
                            .arguments = tc.function.arguments,
                        };
                        input_count += 1;
                    }
                }
            } else if (msg.role == .tool) {
                // Gateway (Console Go → upstream, url_style="openai-response") validates `function_call_output` strictly.
                const final_output = boundedToolOutput(arena_alloc, toolResultString(arena_alloc, msg));
                const cid = msg.tool_call_id orelse "";
                if (cid.len == 0) {
                    // An empty call_id can never pair with a function_call — emitting it poisons the whole request, so skip + log.
                    self.log_fmt(.err, "[RESPONSES] skipping function_call_output with empty call_id (output len={d})", .{final_output.len});
                    continue;
                }
                input_items[input_count] = .{
                    .item_type = "function_call_output",
                    .call_id = cid,
                    .output = final_output,
                };
                input_count += 1;

                // `function_call_output` is text-only, so a tool's picture follows as a user message with input_image parts.
                if (msg.content_parts) |parts| {
                    var image_count: usize = 0;
                    for (parts) |part| {
                        if (part.image_url != null) image_count += 1;
                    }
                    if (image_count > 0) {
                        const contents = try arena_alloc.alloc(ResponsesInputContent, image_count);
                        var k: usize = 0;
                        for (parts) |part| {
                            const img = part.image_url orelse continue;
                            contents[k] = .{
                                .content_type = "input_image",
                                .image_url = img.url orelse "",
                                .detail = img.detail orelse "auto",
                            };
                            k += 1;
                        }
                        input_items[input_count] = .{
                            .item_type = "message",
                            .role = "user",
                            .content = contents,
                        };
                        input_count += 1;
                    }
                }
            }
        }

        var json_tools: ?[]ResponsesTool = null;
        if (params.tools.len > 0) {
            const tool_slice = try arena_alloc.alloc(ResponsesTool, params.tools.len);
            for (params.tools, 0..) |tool, i| {
                const props = tool.function.parameters.properties;
                const json_props = try arena_alloc.alloc(ToolProperty, props.len);
                for (props, 0..) |prop, j| {
                    json_props[j] = prop;
                }
                tool_slice[i] = .{
                    .name = tool.function.name,
                    .description = tool.function.description,
                    .parameters = .{
                        .properties = json_props,
                        .required = tool.function.parameters.required,
                    },
                };
            }
            json_tools = tool_slice;
        }

        const resolved_max_tokens: usize = params.max_tokens orelse self.maxTokens;

        var reasoning: ?ResponsesReasoning = null;
        if (self.reasoningEffort) |eff| {
            if (eff.len > 0) reasoning = .{ .effort = eff };
        }
        // Do NOT auto-map `thinkingEnabled` → reasoning.

        const req = ResponsesRequest{
            .model = self.model,
            .input = input_items[0..input_count],
            .instructions = instructions,
            .max_output_tokens = resolved_max_tokens,
            .stream = stream,
            .temperature = params.temperature orelse self.temperature,
            .reasoning = reasoning,
            .tools = json_tools,
            .tool_choice = if (json_tools != null) "auto" else null,
            .store = false,
            .user = if (self.userIdentifier.len > 0) self.userIdentifier else null,
        };

        var aw2: std.Io.Writer.Allocating = .init(allocator);
        try aw2.writer.print("{f}", .{std.json.fmt(req, .{})});
        const out = try aw2.toOwnedSlice();
        if (std.mem.eql(u8, self.UrlStyle, "openai-response")) {}
        return out;
    }

    pub const CallError = error{
        BuildRequestFailed,
        InvalidUri,
        AuthFailed,
        HttpRequestFailed,
        SendBodyFailed,
        ReceiveFailed,
        ParseJsonFailed,
        ApiError,
        NoChoices,
        AllocFailed,
        /// Profile selects url_style="claude-code" (local CLI backend).
        ClaudeCodeNotWired,
        WriteFailed,
        OutOfMemory,
        Cancelled,
        /// Overall read deadline (HttpOptions.read_timeout_ms) was exceeded.
        StreamTimeout,
        /// No new bytes for HttpOptions.idle_timeout_ms after readSliceShort returned.
        StreamIdleTimeout,
        /// Mid-stream transport error (e.g. ConnectionResetByPeer from keepalive).
        StreamInterrupted,
        /// Stream ended with 0 chunks and no clean-end signal.
        StreamEmpty,
        /// The provider refused the request body itself: the same bytes will be refused again, so do not retry.
        RequestRejected,
    };

    pub fn parse_sse_line(_: Agent, line: []const u8) ?[]const u8 {
        if (line.len == 0) return null;
        if (!std.mem.startsWith(u8, line, "data: ")) return null;
        const data = line[6..];
        if (std.mem.eql(u8, data, "[DONE]")) return null;
        return data;
    }

    pub fn parse_stream_chunk(self: *Agent, data: []const u8, arena: std.mem.Allocator) ?StreamChunk {
        // Anthropic uses a different SSE event shape (`event:` + `data:` pairs with a `type` field, not `choices[0].delta`).
        if (std.mem.eql(u8, self.UrlStyle, "openai-response")) {
            return self.parse_responses_stream_chunk(data, arena);
        }
        if (std.mem.eql(u8, self.UrlStyle, "anthropic")) {
            return self.parse_anthropic_stream_chunk(data, arena);
        }
        const wire = json.parseFromSliceLeaky(WireChatChunk, arena, data, .{ .ignore_unknown_fields = true }) catch |err| {
            const max_data_len = 200;
            const truncated = data.len > max_data_len;
            const data_to_log = if (truncated) data[0..max_data_len] else data;
            if (truncated) {
                self.log_fmt(.err, "JSON parse failed: {s}\nData (truncated): {s}...", .{ @errorName(err), data_to_log });
            } else {
                self.log_fmt(.err, "JSON parse failed: {s}\nData: {s}", .{ @errorName(err), data_to_log });
            }
            return null;
        };

        var chunk: StreamChunk = .{};

        const choices = wire.choices orelse &.{};
        if (choices.len > 0) {
            const choice = choices[0];
            if (choice.finish_reason) |reason| chunk.finish_reason = FinishReason.from_str(reason);
            if (choice.delta orelse choice.message) |message| {
                // An array-shaped `content` is parts, not text tokens.
                if (message.content) |content| {
                    if (content == .string) chunk.content = nonEmpty(content.string);
                }
                chunk.reasoning_content = nonEmpty(message.reasoning_content);
                const tool_calls = message.tool_calls orelse &.{};
                if (tool_calls.len > 0) {
                    const deltas = arena.alloc(ToolCallDelta, tool_calls.len) catch |err| {
                        self.log_fmt(.err, "Error allocating ToolCallDelta: {s}", .{@errorName(err)});
                        return null;
                    };
                    for (tool_calls, 0..) |call, i| {
                        deltas[i] = .{
                            .index = call.index orelse i,
                            .id = nonEmpty(call.id),
                            .function_name = nonEmpty(if (call.function) |func| func.name else null),
                            .function_arguments = nonEmpty(if (call.function) |func| func.arguments else null),
                        };
                    }
                    chunk.tool_calls_delta = deltas;
                }
            }
        }

        // `usage` stays a Value so a malformed counter costs the call its usage, not its content; the typed struct reads it below.
        if (wire.usage) |usage_value| {
            if (WireUsage.fromValue(arena, usage_value)) |usage| chunk.usage = usage.toChatCompletionsUsage();
        }

        return chunk;
    }

    /// Anthropic streaming-SSE → StreamChunk mapper.
    fn parse_anthropic_stream_chunk(
        self: *Agent,
        data: []const u8,
        arena: std.mem.Allocator,
    ) ?StreamChunk {
        const parsed = json.parseFromSlice(json.Value, arena, data, .{}) catch |err| {
            const max_data_len = 200;
            const truncated = data.len > max_data_len;
            const data_to_log = if (truncated) data[0..max_data_len] else data;
            if (truncated) {
                self.log_fmt(.err, "Anthropic SSE JSON parse failed: {s}\nData (truncated): {s}...", .{ @errorName(err), data_to_log });
            } else {
                self.log_fmt(.err, "Anthropic SSE JSON parse failed: {s}\nData: {s}", .{ @errorName(err), data_to_log });
            }
            return null;
        };
        defer parsed.deinit();

        const root = parsed.value;
        const type_val = root.object.get("type") orelse return null;
        if (type_val != .string) return null;
        const event_type = type_val.string;

        if (std.mem.eql(u8, event_type, "message_start")) {
            // Cache input_tokens from message.message.usage.input_tokens.
            const message = root.object.get("message") orelse return null;
            if (message != .object) return null;
            const usage = message.object.get("usage") orelse return null;
            if (usage != .object) return null;
            if (usage.object.get("input_tokens")) |it| {
                if (it == .integer) self._anthropic_input_tokens = @intCast(it.integer);
            }
            // Cache the cache-shaped fields too — some relays send them at message_start but not at message_delta, and the first-delta usage chunk below folds both into …
            if (usage.object.get("cache_read_input_tokens")) |cr| {
                if (cr == .integer) self._anthropic_cache_read_tokens = @intCast(cr.integer);
            }
            if (usage.object.get("cache_creation_input_tokens")) |cc| {
                if (cc == .integer) self._anthropic_cache_creation_tokens = @intCast(cc.integer);
            }
            return null;
        }

        var chunk: StreamChunk = .{};

        if (std.mem.eql(u8, event_type, "content_block_start")) {
            const index = root.object.get("index") orelse return null;
            const cb = root.object.get("content_block") orelse return null;
            if (index != .integer or cb != .object) return null;
            const cb_type = cb.object.get("type") orelse return null;
            if (cb_type != .string) return null;
            // Only tool_use blocks need a tool_calls_delta here (text /thinking blocks just carry content deltas — handled below).
            if (!std.mem.eql(u8, cb_type.string, "tool_use")) return null;

            const id_val = cb.object.get("id") orelse return null;
            const name_val = cb.object.get("name") orelse return null;
            if (id_val != .string or name_val != .string) return null;

            const delta_slice = arena.alloc(ToolCallDelta, 1) catch return null;
            delta_slice[0] = .{
                .index = @intCast(index.integer),
                .id = id_val.string,
                .function_name = name_val.string,
            };
            chunk.tool_calls_delta = delta_slice;
        } else if (std.mem.eql(u8, event_type, "content_block_delta")) {
            const index_val = root.object.get("index") orelse return null;
            const delta = root.object.get("delta") orelse return null;
            if (index_val != .integer or delta != .object) return null;
            const index: usize = @intCast(index_val.integer);

            const delta_type = delta.object.get("type") orelse return null;
            if (delta_type != .string) return null;

            if (std.mem.eql(u8, delta_type.string, "text_delta")) {
                const text = delta.object.get("text") orelse return null;
                if (text != .string) return null;
                chunk.content = text.string;
            } else if (std.mem.eql(u8, delta_type.string, "thinking_delta")) {
                const thinking = delta.object.get("thinking") orelse return null;
                if (thinking != .string) return null;
                chunk.reasoning_content = thinking.string;
            } else if (std.mem.eql(u8, delta_type.string, "input_json_delta")) {
                const partial = delta.object.get("partial_json") orelse return null;
                if (partial != .string) return null;
                const delta_slice = arena.alloc(ToolCallDelta, 1) catch return null;
                delta_slice[0] = .{
                    .index = index,
                    .function_arguments = partial.string,
                };
                chunk.tool_calls_delta = delta_slice;
            } else {
                return null; // unknown delta.type — ignore
            }

            // Emit a usage chunk on the FIRST delta so the aggregator sees the cached input_tokens count.
            if (self._anthropic_input_tokens > 0 and !self._anthropic_usage_emitted) {
                const cached_creation = self._anthropic_cache_creation_tokens;
                const cached_read = self._anthropic_cache_read_tokens;
                const prompt_first_delta: u32 = self._anthropic_input_tokens + cached_creation + cached_read;
                chunk.usage = .{
                    .prompt_tokens = prompt_first_delta,
                    .completion_tokens = 0,
                    .total_tokens = prompt_first_delta,
                    .cache_creation_input_tokens = cached_creation,
                    .cache_read_input_tokens = cached_read,
                };
                self._anthropic_usage_emitted = true;
            }
        } else if (std.mem.eql(u8, event_type, "message_delta")) {
            const delta = root.object.get("delta") orelse return null;
            if (delta != .object) return null;
            if (delta.object.get("stop_reason")) |sr| {
                if (sr == .string) {
                    chunk.finish_reason = FinishReason.from_str(map_anthropic_stop_reason(sr.string));
                }
            }
            // Anthropic's `message_delta.usage` carries the AUTHORITATIVE token counts for the call.
            if (root.object.get("usage")) |usage_val| {
                if (usage_val == .object) {
                    var input_tokens: u32 = self._anthropic_input_tokens;
                    var cache_creation_tokens: u32 = self._anthropic_cache_creation_tokens;
                    var cache_read_tokens: u32 = self._anthropic_cache_read_tokens;
                    var output_tokens: u32 = 0;

                    if (usage_val.object.get("input_tokens")) |it| {
                        if (it == .integer) input_tokens = @intCast(it.integer);
                    }
                    if (usage_val.object.get("cache_creation_input_tokens")) |cc| {
                        if (cc == .integer) cache_creation_tokens = @intCast(cc.integer);
                    }
                    if (usage_val.object.get("cache_read_input_tokens")) |cr| {
                        if (cr == .integer) cache_read_tokens = @intCast(cr.integer);
                    }
                    if (usage_val.object.get("output_tokens")) |ot| {
                        if (ot == .integer) output_tokens = @intCast(ot.integer);
                    }

                    if (output_tokens > 0) {
                        const prompt_tokens: u32 = input_tokens + cache_creation_tokens + cache_read_tokens;
                        chunk.usage = .{
                            .prompt_tokens = prompt_tokens,
                            .completion_tokens = output_tokens,
                            .total_tokens = prompt_tokens + output_tokens,
                            .cache_creation_input_tokens = cache_creation_tokens,
                            .cache_read_input_tokens = cache_read_tokens,
                        };
                    }
                }
            }
        } else {
            // message_stop, content_block_stop, ping, anything else — no-op.
            return null;
        }

        return chunk;
    }

    /// Anthropic's stop_reason strings don't match OpenAI's.
    fn map_anthropic_stop_reason(s: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, s, "end_turn")) return "stop";
        if (std.mem.eql(u8, s, "tool_use")) return "tool_calls";
        if (std.mem.eql(u8, s, "max_tokens")) return "length";
        if (std.mem.eql(u8, s, "stop_sequence")) return "stop";
        if (std.mem.eql(u8, s, "refusal")) return "content_filter";
        return null;
    }

    /// OpenAI Responses API streaming-SSE → StreamChunk mapper.
    fn parse_responses_stream_chunk(self: *Agent, data: []const u8, arena: std.mem.Allocator) ?StreamChunk {
        const parsed = json.parseFromSlice(json.Value, arena, data, .{}) catch |err| {
            const max_data_len = 200;
            const truncated = data.len > max_data_len;
            const data_to_log = if (truncated) data[0..max_data_len] else data;
            if (truncated) {
                self.log_fmt(.err, "Responses SSE JSON parse failed: {s}\nData (truncated): {s}...", .{ @errorName(err), data_to_log });
            } else {
                self.log_fmt(.err, "Responses SSE JSON parse failed: {s}\nData: {s}", .{ @errorName(err), data_to_log });
            }
            return null;
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return null;
        const type_val = root.object.get("type") orelse return null;
        if (type_val != .string) return null;
        const event_type = type_val.string;

        var chunk: StreamChunk = .{};

        // Text deltas — may appear as `response.output_text.delta` with field `delta`
        if (std.mem.eql(u8, event_type, "response.output_text.delta")) {
            const delta = root.object.get("delta") orelse return null;
            if (delta != .string) return null;
            if (delta.string.len == 0) return null;
            chunk.content = delta.string;
            return chunk;
        }
        if (std.mem.eql(u8, event_type, "response.output_text.annotation.added")) {
            return null;
        }
        if (std.mem.eql(u8, event_type, "response.output_text.done")) {
            return null;
        }
        if (std.mem.eql(u8, event_type, "response.refusal.delta")) {
            const delta = root.object.get("delta") orelse return null;
            if (delta != .string) return null;
            chunk.content = delta.string;
            return chunk;
        }
        if (std.mem.eql(u8, event_type, "response.refusal.done")) {
            return null;
        }
        // Reasoning deltas (Responses reasoning uses several names)
        if (std.mem.eql(u8, event_type, "response.reasoning_text.delta") or
            std.mem.eql(u8, event_type, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, event_type, "response.reasoning.delta"))
        {
            const delta = root.object.get("delta") orelse root.object.get("text") orelse return null;
            if (delta != .string) return null;
            chunk.reasoning_content = delta.string;
            return chunk;
        }
        if (std.mem.eql(u8, event_type, "response.reasoning_text.done") or
            std.mem.eql(u8, event_type, "response.reasoning_summary_text.done"))
        {
            // `done` carries the final `text` for the part — use it as fallback when deltas were not emitted or were dropped.
            const text = root.object.get("text") orelse return null;
            if (text != .string) return null;
            if (text.string.len == 0) return null;
            chunk.reasoning_content = text.string;
            return chunk;
        }
        // Reasoning summary part boundaries — `added`/`done` carry `part` with `{type:"summary_text", text:"..."}`.
        if (std.mem.eql(u8, event_type, "response.reasoning_summary_part.added") or
            std.mem.eql(u8, event_type, "response.reasoning_summary_part.done"))
        {
            const part = root.object.get("part") orelse return null;
            if (part != .object) return null;
            const t = part.object.get("text") orelse return null;
            if (t != .string or t.string.len == 0) return null;
            chunk.reasoning_content = t.string;
            return chunk;
        }
        // Tool call start — `response.output_item.added` with item.type == "function_call"
        if (std.mem.eql(u8, event_type, "response.output_item.added")) {
            const item = root.object.get("item") orelse return null;
            if (item != .object) return null;
            const item_type = item.object.get("type") orelse return null;
            if (item_type != .string) return null;
            if (!std.mem.eql(u8, item_type.string, "function_call")) return null;
            const call_id = item.object.get("call_id") orelse item.object.get("id") orelse return null;
            const name_val = item.object.get("name") orelse return null;
            if (call_id != .string or name_val != .string) return null;
            // output_index is the tool index for the aggregator
            var idx: usize = 0;
            if (root.object.get("output_index")) |ov| {
                if (ov == .integer) idx = @intCast(ov.integer);
            }
            const slice = arena.alloc(ToolCallDelta, 1) catch return null;
            slice[0] = .{
                .index = idx,
                .id = call_id.string,
                .function_name = name_val.string,
            };
            chunk.tool_calls_delta = slice;
            return chunk;
        }
        // Tool arguments deltas
        if (std.mem.eql(u8, event_type, "response.function_call_arguments.delta")) {
            const delta = root.object.get("delta") orelse return null;
            if (delta != .string) return null;
            var idx: usize = 0;
            if (root.object.get("output_index")) |ov| {
                if (ov == .integer) idx = @intCast(ov.integer);
            } else if (root.object.get("item_id")) |_| {
                idx = 0;
            }
            const slice = arena.alloc(ToolCallDelta, 1) catch return null;
            slice[0] = .{
                .index = idx,
                .function_arguments = delta.string,
            };
            chunk.tool_calls_delta = slice;
            return chunk;
        }
        if (std.mem.eql(u8, event_type, "response.function_call_arguments.done")) {
            // Final arguments already assembled via deltas; emit one more delta with full arguments so aggregator finalizes
            const args = root.object.get("arguments") orelse return null;
            if (args != .string) return null;
            // If we already streamed deltas, this is duplicate;aggregator appends, so only emit if non-empty and not already covered We emit as a final chunk only if the …
            return null;
        }
        // Custom tool deltas (future proof)
        if (std.mem.eql(u8, event_type, "response.custom_tool_call_input.delta")) {
            const delta = root.object.get("delta") orelse root.object.get("input") orelse return null;
            if (delta != .string) return null;
            var idx: usize = 0;
            if (root.object.get("output_index")) |ov| {
                if (ov == .integer) idx = @intCast(ov.integer);
            }
            const slice = arena.alloc(ToolCallDelta, 1) catch return null;
            slice[0] = .{ .index = idx, .function_arguments = delta.string };
            chunk.tool_calls_delta = slice;
            return chunk;
        }
        // Reasoning item done — the per-item finalization carries the complete summary + id + encrypted_content for that reasoning item.
        if (std.mem.eql(u8, event_type, "response.output_item.done")) {
            const item = root.object.get("item") orelse return null;
            if (item != .object) return null;
            const it = item.object.get("type") orelse return null;
            if (it != .string or !std.mem.eql(u8, it.string, "reasoning")) return null;
            var has_summary = false;
            var buf: std.ArrayList(u8) = .empty;
            if (item.object.get("summary")) |sv| {
                if (sv == .array) {
                    for (sv.array.items) |si| {
                        if (si != .object) continue;
                        const tv = si.object.get("text") orelse continue;
                        if (tv != .string or tv.string.len == 0) continue;
                        if (has_summary) buf.appendSlice(arena, "\n") catch continue;
                        buf.appendSlice(arena, tv.string) catch continue;
                        has_summary = true;
                    }
                }
            }
            if (has_summary and buf.items.len > 0) chunk.reasoning_content = buf.items;
            if (item.object.get("id")) |idv| {
                if (idv == .string and idv.string.len > 0) chunk.reasoning_id = idv.string;
            }
            if (item.object.get("encrypted_content")) |ev| {
                if (ev == .string and ev.string.len > 0) chunk.reasoning_encrypted_content = ev.string;
            }
            // Don't return yet if only id/enc without summary — let it flow as terminal-like chunk so aggregator captures id/enc.
            if (chunk.reasoning_content != null or chunk.reasoning_id != null or chunk.reasoning_encrypted_content != null) return chunk;
            return null;
        }

        // Terminal events — carry finish_reason + usage
        if (std.mem.eql(u8, event_type, "response.completed") or
            std.mem.eql(u8, event_type, "response.incomplete") or
            std.mem.eql(u8, event_type, "response.failed"))
        {
            const response = root.object.get("response") orelse root;
            if (response != .object) return null;
            // finish_reason: Responses uses status + incomplete_details.reason
            if (response.object.get("status")) |status_val| {
                if (status_val == .string) {
                    if (std.mem.eql(u8, status_val.string, "completed")) {
                        chunk.finish_reason = .stop;
                    } else if (std.mem.eql(u8, status_val.string, "failed")) {
                        chunk.finish_reason = .content_filter;
                    } else if (std.mem.eql(u8, status_val.string, "incomplete")) {
                        // check reason
                        if (response.object.get("incomplete_details")) |inc| {
                            if (inc == .object) {
                                if (inc.object.get("reason")) |r| {
                                    if (r == .string and std.mem.eql(u8, r.string, "max_output_tokens")) {
                                        chunk.finish_reason = .length;
                                    } else {
                                        chunk.finish_reason = .stop;
                                    }
                                } else chunk.finish_reason = .stop;
                            } else chunk.finish_reason = .stop;
                        } else chunk.finish_reason = .stop;
                    } else {
                        chunk.finish_reason = .stop;
                    }
                }
            } else {
                chunk.finish_reason = .stop;
            }

            // FIX: The Responses API has NO distinct terminal status for tool calls — `status` stays "completed" even when the model emitted one or more function_call items.
            if (response.object.get("output")) |output_val| {
                if (output_val == .array) {
                    for (output_val.array.items) |item| {
                        if (item != .object) continue;
                        const item_type = item.object.get("type") orelse continue;
                        if (item_type != .string) continue;
                        if (std.mem.eql(u8, item_type.string, "function_call")) {
                            chunk.finish_reason = .tool_calls;
                            break;
                        }
                    }
                }
            }

            // Capture reasoning metadata from terminal output: id, encrypted_content, and summary[] fallback for reasoning_content.
            if (response.object.get("output")) |output_val| {
                if (output_val == .array) {
                    var first_reasoning_id: ?[]const u8 = null;
                    var first_encrypted: ?[]const u8 = null;
                    var summary_buf: std.ArrayList(u8) = .empty;
                    var has_summary = false;
                    for (output_val.array.items) |item| {
                        if (item != .object) continue;
                        const item_type = item.object.get("type") orelse continue;
                        if (item_type != .string) continue;
                        if (!std.mem.eql(u8, item_type.string, "reasoning")) continue;
                        if (first_reasoning_id == null) {
                            if (item.object.get("id")) |id_val| {
                                if (id_val == .string and id_val.string.len > 0) {
                                    first_reasoning_id = id_val.string;
                                }
                            }
                        }
                        if (first_encrypted == null) {
                            if (item.object.get("encrypted_content")) |enc_val| {
                                if (enc_val == .string and enc_val.string.len > 0) {
                                    first_encrypted = enc_val.string;
                                }
                            }
                        }
                        if (item.object.get("summary")) |summary_val| {
                            if (summary_val == .array) {
                                for (summary_val.array.items) |s_item| {
                                    if (s_item != .object) continue;
                                    const text_val = s_item.object.get("text") orelse continue;
                                    if (text_val != .string) continue;
                                    if (text_val.string.len == 0) continue;
                                    if (has_summary) {
                                        summary_buf.appendSlice(arena, "\n") catch continue;
                                    }
                                    summary_buf.appendSlice(arena, text_val.string) catch continue;
                                    has_summary = true;
                                }
                            }
                        }
                    }
                    if (first_reasoning_id) |rid| chunk.reasoning_id = rid;
                    if (first_encrypted) |enc| chunk.reasoning_encrypted_content = enc;
                    if (has_summary and summary_buf.items.len > 0) {
                        chunk.reasoning_content = summary_buf.items;
                    }
                }
            }

            if (response.object.get("usage")) |usage_val| {
                if (WireUsage.fromValue(arena, usage_val)) |wire| {
                    chunk.usage = wire.toResponsesUsage();
                }
            }
            // If no explicit finish_reason yet but we have usage, default to stop
            if (chunk.finish_reason == null) chunk.finish_reason = .stop;
            return chunk;
        }
        // Ignored lifecycle events: response.created, response.in_progress, response.queued, response.content_part.added/done, response.output_item.done …
        return null;
    }
    /// One turn, with the provider-route fallback: a refusal on the chat/completions route retries once on the `/responses` sibling.
    pub fn callStreaming(
        self: *Agent,
        params: AgentCall,
        ctx: ?*anyopaque,
        callback: StreamCallback,
    ) CallError!CallResponse {
        if (self.origin_base_url.len == 0) self.origin_base_url = self.baseUrl;
        if (isLearnedResponsesRoute(self.io, self.model, self.origin_base_url)) _ = self.switchToResponsesRoute();

        const first = self.callStreamingOnce(params, ctx, callback) catch |err| {
            if (err != error.RequestRejected or !self.switchToResponsesRoute()) return err;
            self.log_fmt(.warn, "[STREAM] the chat/completions route refused this model — retrying this turn on {s}", .{self.baseUrl});
            return self.callStreamingOnce(params, ctx, callback);
        };
        return first;
    }

    /// Point this call at the Responses sibling of the configured route, and remember the pair so later turns skip the refusal.
    fn switchToResponsesRoute(self: *Agent) bool {
        if (!std.mem.eql(u8, self.UrlStyle, "openai")) return false;
        const sibling = responsesSiblingUrl(self.allocator, self.baseUrl) orelse return false;
        if (self.fallback_url) |url| self.allocator.free(url);
        self.fallback_url = sibling;
        self.baseUrl = sibling;
        self.UrlStyle = "openai-response";
        learnResponsesRoute(self.io, self.model, if (self.origin_base_url.len > 0) self.origin_base_url else self.baseUrl);
        return true;
    }

    fn callStreamingOnce(
        self: *Agent,
        params: AgentCall,
        ctx: ?*anyopaque,
        callback: StreamCallback,
    ) CallError!CallResponse {
        self.log_fmt(.info, "[STREAM START] model={s} | messages={} | tools={} | streaming=true", .{
            self.model, params.messages.len, params.tools.len,
        });

        // Claude Code profiles select the local CLI backend, not HTTP.
        if (std.mem.eql(u8, self.backend, "claude-code")) {
            const detail = std.fmt.allocPrint(
                self.allocator,
                "profile uses backend=\"claude-code\" (model=\"{s}\") but CLI execution is not wired yet (Phase 1: configuration only). Install the CLI (https://docs.anthropic.com/en/docs/claude-code) and run `claude login`, or set the profile's backend back to \"http\".",
                .{self.model},
            ) catch null;
            if (detail) |d| {
                if (self.last_error_message) |prev| self.allocator.free(prev);
                self.last_error_message = d;
            }
            self.log_fmt(.err, "[STREAM] claude-code backend not wired yet (model={s})", .{self.model});
            return error.ClaudeCodeNotWired;
        }

        if (opencode_mod.isOpencodeBackend(self.backend)) {
            return self.callOpencodeCli(params, ctx, callback);
        }

        // Reset per-call Anthropic parser scratch state.
        self._anthropic_input_tokens = 0;
        self._anthropic_usage_emitted = false;
        self._anthropic_cache_read_tokens = 0;
        self._anthropic_cache_creation_tokens = 0;

        // 1. Build JSON body — dispatch on UrlStyle.
        var json_body: []u8 = undefined;
        if (std.mem.eql(u8, self.UrlStyle, "openai-response")) {
            json_body = self.buildJsonResponsesRequest(params, true) catch |err| {
                self.log_error("buildJsonResponsesRequest", err, null);
                return error.BuildRequestFailed;
            };
        } else if (std.mem.eql(u8, self.UrlStyle, "openai")) {
            json_body = self.buildJsonOpenAIRequest(params, true) catch |err| {
                self.log_error("buildJsonRequest", err, null);
                return error.BuildRequestFailed;
            };
        } else if (std.mem.eql(u8, self.UrlStyle, "anthropic")) {
            json_body = self.buildJsonAnthropicRequest(params, true) catch |err| {
                self.log_error("buildJsonAnthropicRequest", err, null);
                return error.BuildRequestFailed;
            };
        } else {
            json_body = self.buildJsonOpenAIRequest(params, true) catch |err| {
                self.log_error("buildJsonRequest", err, null);
                return error.BuildRequestFailed;
            };
        }

        defer self.allocator.free(json_body);

        const estimated_tokens = @divFloor(json_body.len + 3, 4);
        self.log_fmt(.info, "[TOKEN ESTIMATE] sending ~{} tokens ({} bytes)", .{ estimated_tokens, json_body.len });

        const json_preview_len = if (json_body.len > 500) 500 else json_body.len;
        const json_ellipsis = if (json_body.len > 500) "..." else "";
        self.log_fmt(.debug, "[STREAM REQUEST] JSON body ({} bytes): {s}{s}", .{ json_body.len, json_body[0..json_preview_len], json_ellipsis });

        // 2.
        const uri_str = std.mem.concat(self.allocator, u8, &.{self.baseUrl}) catch |err| {
            self.log_error("concat URI", err, null);
            return error.OutOfMemory;
        };
        defer self.allocator.free(uri_str);

        // Validate the URL scheme BEFORE handing it to libcurl. libcurl returns CURLE_UNSUPPORTED_PROTOCOL (LocalError.UnsupportedProtocol) for any URL it can't parse a …
        const has_http_scheme = std.mem.startsWith(u8, uri_str, "http://") or
            std.mem.startsWith(u8, uri_str, "https://");
        if (!has_http_scheme) {
            const detail = std.fmt.allocPrint(
                self.allocator,
                "baseUrl+endpoint={s} has no http:// or https:// scheme — check api_key/model/base_url in config",
                .{uri_str},
            ) catch null;
            if (detail) |d| {
                if (self.last_error_message) |prev| self.allocator.free(prev);
                self.last_error_message = d;
            }
            self.log_fmt(.err, "[STREAM] unsupported URL scheme (must start with http:// or https://): {s}", .{uri_str});
            return error.InvalidUri;
        }

        // 3.
        var auth_value: ?[]u8 = null;
        defer if (auth_value) |v| self.allocator.free(v);

        // 4. Build the custom_http_client.Request.
        var header_buf: [8]custom_http_client.Header = undefined;
        var header_count: usize = 0;
        header_buf[header_count] = .{ .name = "content-type", .value = "application/json" };
        header_count += 1;
        const auth_count = authHeaders(
            self.allocator,
            self.UrlStyle,
            self.apiKey,
            header_buf[header_count..],
            &auth_value,
        ) catch |err| {
            self.log_error("compose auth headers", err, null);
            return error.OutOfMemory;
        };
        header_count += auth_count;
        header_buf[header_count] = .{ .name = "accept-encoding", .value = "identity" };
        header_count += 1;
        if (self.sessionId.len > 0) {
            header_buf[header_count] = .{ .name = "x-opencode-session", .value = self.sessionId };
            header_count += 1;
        }
        const req = custom_http_client.Request{
            .method = .POST,
            .url = uri_str,
            .headers = header_buf[0..header_count],
            .body = json_body,
        };

        // 5. Build Options. Standard libcurl timeouts — no custom watchdog.
        const options = custom_http_client.Options{
            .timeout_ms = self.httpOptions.read_timeout_ms,
            .connect_timeout_ms = 30_000,
            .follow_redirects = false,
            .verify_ssl = true,
            .user_agent = "pabrik/1.0",
        };

        // 6. Open the streaming request.
        var stream = self.client.openStream(self.io, req, options) catch |err| {
            self.log_fmt(.err, "[STREAM] openStream failed: {s}", .{@errorName(err)});
            return error.HttpRequestFailed;
        };
        defer stream.deinit();

        const status = stream.statusCode();
        self.log_fmt(.info, "[STREAM] Connected with HTTP {d}", .{status});

        if (status >= 400) {
            self.log_fmt(.err, "[STREAM] HTTP error status: {d}", .{status});
            // Drain the error body so the workflow catch block can log the server's actual reason (rate limit, auth, model not found, context length, etc.) instead of just …
            var body_buf: std.ArrayList(u8) = .empty;
            defer body_buf.deinit(self.allocator);
            const max_body_len: usize = 4096;
            drain_loop: while (body_buf.items.len < max_body_len) {
                const next_chunk = stream.next() catch break :drain_loop;
                if (next_chunk) |chunk| {
                    const remaining = max_body_len - body_buf.items.len;
                    const to_copy = @min(chunk.len, remaining);
                    body_buf.appendSlice(self.allocator, chunk[0..to_copy]) catch break :drain_loop;
                    if (chunk.len > to_copy) break :drain_loop;
                } else break :drain_loop;
            }
            const truncated = body_buf.items.len >= max_body_len;
            if (body_buf.items.len > 0) {
                const msg = std.fmt.allocPrint(
                    self.allocator,
                    "HTTP {d}: {s}{s}",
                    .{ status, body_buf.items, if (truncated) "..." else "" },
                ) catch null;
                if (msg) |m| {
                    if (self.last_error_message) |prev| self.allocator.free(prev);
                    self.last_error_message = m;
                }
            }
            // 400/404/413/422 say the body itself is unacceptable: the same bytes come back rejected, so this is not a retry.
            const request_refused = status == 400 or status == 404 or status == 413 or status == 422;
            if (request_refused) {
                if (describeUpstreamRejection(self.allocator, body_buf.items, self.UrlStyle)) |diagnosis| {
                    self.setLastError(diagnosis);
                    self.allocator.free(diagnosis);
                    self.log_fmt(.err, "[STREAM] provider refused the request body (HTTP {d}) — not retryable", .{status});
                    return error.RequestRejected;
                }
            }
            return error.ApiError;
        }

        // 7. SSE scanner for line-by-line reads.
        var scanner = custom_http_client.StreamScanner.init(&stream, false);
        defer scanner.deinit();

        // 8. Aggregator.
        var aggregator = StreamingAggregator.init(self.allocator);
        defer aggregator.deinit();

        var line_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer line_arena.deinit();

        // Raw SSE sample buffer.
        var raw_sse_sample: std.ArrayList(u8) = .empty;
        defer raw_sse_sample.deinit(self.allocator);
        const max_raw_sse_sample_len: usize = 2048;

        var chunk_count: usize = 0;
        var stream_ended_cleanly = false;

        // 9. SSE loop.
        var scanner_null_count: u32 = 0;
        while (true) {
            // Cancellation check — the only place a MID-stream stop can be observed.
            if (params.cancel_fn) |should_cancel| {
                if (should_cancel()) {
                    stream.cancel();
                    self.log_fmt(.info, "[STREAM] cancelled by caller after {} chunk(s)", .{chunk_count});
                    return error.Cancelled;
                }
            }
            const next_result = scanner.next() catch |err| {
                // Classify cancellation BEFORE anything else.
                if (err == error.Cancelled) return error.Cancelled;
                if (params.cancel_fn) |should_cancel| {
                    if (should_cancel()) {
                        stream.cancel();
                        return error.Cancelled;
                    }
                }
                self.log_fmt(.err, "[STREAM] scanner.next failed: {s}", .{@errorName(err)});
                // Surface the underlying scanner error name to the workflow catch block so it can tell apart a parse failure from a network drop from an EOF mid-line, instead of …
                const detail: ?[]u8 = if (err == error.UnsupportedProtocol and
                    std.mem.startsWith(u8, uri_str, "https://"))
                    std.fmt.allocPrint(
                        self.allocator,
                        "scanner.next failed after {d} chunk(s): UnsupportedProtocol — vendored libcurl was built --disable-ssl (see kabelweb/scripts/build-vendor-curl.sh); URL must be http:// until OpenSSL is vendored, or change base_url in ~/.config/pabrik/config.json to an http:// endpoint",
                        .{chunk_count},
                    ) catch null
                else
                    std.fmt.allocPrint(
                        self.allocator,
                        "scanner.next failed after {d} chunk(s): {s}",
                        .{ chunk_count, @errorName(err) },
                    ) catch null;
                if (detail) |d| {
                    if (self.last_error_message) |prev| self.allocator.free(prev);
                    self.last_error_message = d;
                }
                if (err == error.OperationTimedOut) return error.StreamTimeout;
                return error.StreamInterrupted;
            };
            if (next_result) |line| {
                scanner_null_count = 0;
                if (self.parse_sse_line(line)) |data| {
                    _ = line_arena.reset(.retain_capacity);
                    if (self.parse_stream_chunk(data, line_arena.allocator())) |chunk| {
                        chunk_count += 1;
                        callback(ctx, chunk);
                        aggregator.process_chunk(chunk) catch {};
                    } else {
                        self.log_fmt(.err, "[STREAM] parse_stream_chunk returned null for: {s}", .{data});
                        // Capture the raw SSE data line for the final-error message — only while chunk_count == 0 (i.e. the server's first lines are still unparsed).
                        if (chunk_count == 0 and raw_sse_sample.items.len < max_raw_sse_sample_len) {
                            raw_sse_sample.appendSlice(self.allocator, data) catch {};
                            raw_sse_sample.append(self.allocator, '\n') catch {};
                        }
                    }
                } else {
                    // parse_sse_line returned null: this line isn't a `data
                    if (chunk_count == 0 and raw_sse_sample.items.len < max_raw_sse_sample_len) {
                        raw_sse_sample.appendSlice(self.allocator, line) catch {};
                        raw_sse_sample.append(self.allocator, '\n') catch {};
                    }
                }
                continue;
            }
            // next() returned null.
            scanner_null_count += 1;
            if (scanner_null_count >= 2) break;
        }

        // A cancel can also land in the window between the final chunk and the loop exit above.
        if (params.cancel_fn) |should_cancel| {
            if (should_cancel()) {
                stream.cancel();
                return error.Cancelled;
            }
        }

        // 10.
        if (aggregator.finish_reason == null) {
            self.log_fmt(.err, "[STREAM] stream ended without finish_reason (chunks={})", .{chunk_count});
            // Some gateways wrap the upstream's refusal in a 200 stream body: an error object, zero chunks, no finish_reason.
            if (describeUpstreamRejection(self.allocator, raw_sse_sample.items, self.UrlStyle)) |diagnosis| {
                self.setLastError(diagnosis);
                self.allocator.free(diagnosis);
                self.log_fmt(.err, "[STREAM] provider refused the request inside a 200 stream body — not retryable", .{});
                return error.RequestRejected;
            }
            // Tell the workflow catch block HOW the stream died and roughly how far it got, so the user can distinguish "the server cut us off after a few tokens" from "it …
            const sample_truncated = raw_sse_sample.items.len >= max_raw_sse_sample_len;
            const sample_for_msg: []const u8 = if (raw_sse_sample.items.len > 0)
                if (sample_truncated)
                    raw_sse_sample.items[0 .. max_raw_sse_sample_len - 3] ++ "..."
                else
                    raw_sse_sample.items
            else
                "";
            const detail: ?[]u8 = if (sample_for_msg.len > 0)
                std.fmt.allocPrint(
                    self.allocator,
                    "stream ended without finish_reason after {d} chunk(s); first server lines: {s}{s}",
                    .{
                        chunk_count,
                        sample_for_msg,
                        // Console Go gateway error when `x-opencode-session` was missing.
                        if (std.mem.indexOf(u8, sample_for_msg, "MissingSessionID") != null)
                            " [hint: provider requires x-opencode-session header — Agent.sessionId was empty or not sent; see https://opencode.ai/docs/go/#where-can-i-use-it]"
                        else
                            "",
                    },
                ) catch null
            else
                std.fmt.allocPrint(
                    self.allocator,
                    "stream ended without finish_reason after {d} chunk(s)",
                    .{chunk_count},
                ) catch null;
            if (detail) |d| {
                if (self.last_error_message) |prev| self.allocator.free(prev);
                self.last_error_message = d;
            }
            return error.StreamInterrupted;
        }
        stream_ended_cleanly = true;

        callback(ctx, .{ .done = true });

        // 11. Finalize.
        const stream_response = aggregator.finalize() catch |err| {
            self.log_error("finalize streaming response", err, null);
            return error.AllocFailed;
        };

        // 12. Cost tracking (matches Agent.zig's pricing).
        const prompt_cost = @as(f64, @floatFromInt(stream_response.usage.prompt_tokens)) * 0.000003;
        const completion_cost = @as(f64, @floatFromInt(stream_response.usage.completion_tokens)) * 0.000015;
        const total_cost = prompt_cost + completion_cost;
        self.log_fmt(.info, "[STREAM] Complete - Prompt: {} | Completion: {} | Total: {} | Est. cost: ${d:.4}", .{
            stream_response.usage.prompt_tokens,
            stream_response.usage.completion_tokens,
            stream_response.usage.total_tokens,
            total_cost,
        });

        return stream_response;
    }

    /// Whether a server line is a refusal of the request itself rather than a transport hiccup.
    fn isUpstreamRejectionSample(sample: []const u8) bool {
        return std.mem.indexOf(u8, sample, "[validation_error]") != null or
            std.mem.indexOf(u8, sample, "Validation failed") != null or
            std.mem.indexOf(u8, sample, "\"upstream_error\"") != null;
    }

    /// The `message` field of an OpenAI-shaped error object, or null when the sample is not one.
    fn upstreamErrorMessage(sample: []const u8) ?[]const u8 {
        const key = std.mem.indexOf(u8, sample, "\"message\"") orelse return null;
        var i = key + "\"message\"".len;
        while (i < sample.len and (sample[i] == ':' or sample[i] == ' ')) i += 1;
        if (i >= sample.len or sample[i] != '"') return null;
        i += 1;
        const start = i;
        while (i < sample.len) : (i += 1) {
            if (sample[i] == '\\') {
                i += 1;
                continue;
            }
            if (sample[i] == '"') return sample[start..i];
        }
        return null;
    }

    /// The request field a validator named, e.g. `input/5/output`; null when the text names none.
    fn rejectedRequestField(text: []const u8) ?[]const u8 {
        const start = std.mem.indexOf(u8, text, "input/") orelse return null;
        var end = start;
        while (end < text.len) : (end += 1) {
            const c = text[end];
            if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '_' or c == '.')) break;
        }
        return text[start..end];
    }

    /// Name a provider refusal so the user can act on it (2026-12-08: subq-savant-1.4-free, `input/5/output` on the chat route).
    pub fn describeUpstreamRejection(allocator: std.mem.Allocator, sample: []const u8, url_style: []const u8) ?[]const u8 {
        if (sample.len == 0 or !isUpstreamRejectionSample(sample)) return null;
        const reason = upstreamErrorMessage(sample) orelse sample;
        const clipped = if (reason.len > 400) reason[0..400] else reason;
        const hint: []const u8 = if (rejectedRequestField(reason)) |field|
            if (std.mem.endsWith(u8, field, "/output") and std.mem.eql(u8, url_style, "openai"))
                " — this model's upstream is Responses-native and its chat/completions route cannot carry tool results:" ++
                    " set the agent's body shape to openai-response and point its base URL at the same gateway's /responses route"
            else
                ""
        else
            "";
        return std.fmt.allocPrint(allocator, "the provider rejected the request body, so retrying cannot help: {s}{s}", .{ clipped, hint }) catch null;
    }

    fn setLastError(self: *Agent, detail: []const u8) void {
        const owned = self.allocator.dupe(u8, detail) catch return;
        if (self.last_error_message) |prev| self.allocator.free(prev);
        self.last_error_message = owned;
    }

    fn opencodeMessageText(msg: AgentMessage, allocator: std.mem.Allocator) ![]const u8 {
        if (msg.content) |c| {
            if (c.len > 0) return c;
        }
        const parts = msg.content_parts orelse return "";
        var out: std.ArrayList(u8) = .empty;
        for (parts) |part| {
            const text = part.text orelse continue;
            if (text.len == 0) continue;
            if (out.items.len > 0) try out.appendSlice(allocator, "\n");
            try out.appendSlice(allocator, text);
        }
        return out.toOwnedSlice(allocator);
    }

    fn opencodePrompt(params: AgentCall, allocator: std.mem.Allocator) ![]u8 {
        const messages = try allocator.alloc(opencode_mod.PromptMessage, params.messages.len);
        for (params.messages, 0..) |msg, i| {
            messages[i] = .{
                .role = msg.role.to_str(),
                .content = try opencodeMessageText(msg, allocator),
            };
        }
        return opencode_mod.buildPrompt(allocator, messages);
    }

    fn callOpencodeCli(
        self: *Agent,
        params: AgentCall,
        ctx: ?*anyopaque,
        callback: StreamCallback,
    ) CallError!CallResponse {
        const allocator = self.allocator;
        const binary = opencode_mod.resolveBinaryPath(self.opencode_binary);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const cli_prompt = opencodePrompt(params, arena) catch return error.OutOfMemory;
        if (cli_prompt.len == 0) {
            self.setLastError("the opencode CLI turn had no message to send");
            return error.BuildRequestFailed;
        }

        const argv = opencode_mod.buildRunArgs(arena, binary, .{
            .model = self.model,
            .agent = self.opencode_agent orelse "",
            .auto_approve = self.opencode_auto orelse true,
            .show_thinking = self.thinkingEnabled,
        }) catch return error.OutOfMemory;

        var result = run_captured.run(allocator, self.io, argv, .{
            .cwd = if (self.opencode_cwd.len > 0) self.opencode_cwd else null,
            .stdin_data = cli_prompt,
            .timeout_ms = self.httpOptions.read_timeout_ms,
            .max_output_bytes = opencode_max_output_bytes,
            .cancel_fn = params.cancel_fn,
        }) catch |err| {
            const detail = switch (err) {
                error.FileNotFound => opencode_mod.describeMissingBinary(allocator, binary),
                else => opencode_mod.describeRunFailure(allocator, binary, self.model, @errorName(err)),
            } catch return error.OutOfMemory;
            defer allocator.free(detail);
            self.setLastError(detail);
            self.log_fmt(.err, "[STREAM] opencode CLI could not start: {s}", .{detail});
            return error.ApiError;
        };
        defer result.deinit(allocator);

        if (result.cancelled) {
            self.log_fmt(.info, "[STREAM] opencode CLI cancelled (model={s})", .{self.model});
            return error.Cancelled;
        }
        if (result.timed_out) {
            const detail = std.fmt.allocPrint(
                allocator,
                "`{s} run --model {s}` exceeded its {d} ms budget and was killed.",
                .{ binary, self.model, self.httpOptions.read_timeout_ms },
            ) catch return error.OutOfMemory;
            defer allocator.free(detail);
            self.setLastError(detail);
            return error.StreamTimeout;
        }

        var content: std.ArrayList(u8) = .empty;
        errdefer content.deinit(allocator);
        var reasoning: std.ArrayList(u8) = .empty;
        errdefer reasoning.deinit(allocator);
        var cli_calls: std.ArrayList(CliToolCall) = .empty;
        errdefer {
            for (cli_calls.items) |call| {
                allocator.free(call.name);
                allocator.free(call.arguments);
                allocator.free(call.output);
                allocator.free(call.status);
            }
            cli_calls.deinit(allocator);
        }
        var usage: Usage = .{};
        var finish: ?FinishReason = null;
        var failure: ?[]const u8 = null;
        defer if (failure) |f| allocator.free(f);

        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, arena, line, .{}) catch continue;
            switch (opencode_mod.parseEventLine(parsed.value)) {
                .text => |text| {
                    content.appendSlice(allocator, text) catch return error.OutOfMemory;
                    callback(ctx, .{ .content = text });
                },
                .reasoning => |text| {
                    reasoning.appendSlice(allocator, text) catch return error.OutOfMemory;
                    callback(ctx, .{ .reasoning_content = text });
                },
                .tool_use => |tool| {
                    const status = if (tool.status.len > 0) tool.status else if (tool.error_message.len > 0) "error" else "completed";
                    cli_calls.append(allocator, .{
                        .name = allocator.dupe(u8, tool.name) catch return error.OutOfMemory,
                        .arguments = allocator.dupe(u8, tool.input) catch return error.OutOfMemory,
                        .output = allocator.dupe(
                            u8,
                            if (tool.error_message.len > 0) tool.error_message else tool.output,
                        ) catch return error.OutOfMemory,
                        .status = allocator.dupe(u8, status) catch return error.OutOfMemory,
                    }) catch return error.OutOfMemory;
                    self.log_fmt(.info, "[STREAM] opencode CLI ran its own tool: {s} ({s})", .{ tool.name, status });
                    callback(ctx, .{ .tool_calls_delta = &.{.{
                        .index = cli_calls.items.len - 1,
                        .function_name = tool.name,
                        .function_arguments = tool.input,
                    }} });
                },
                .step_finish => |step| {
                    usage.prompt_tokens += step.input_tokens;
                    usage.completion_tokens += step.output_tokens;
                    usage.cache_read_input_tokens += step.cache_read_tokens;
                    if (std.mem.eql(u8, step.reason, "stop")) finish = .stop;
                    if (std.mem.eql(u8, step.reason, "length")) finish = .length;
                },
                .failure => |f| {
                    if (failure) |old| allocator.free(old);
                    failure = std.fmt.allocPrint(allocator, "{s}: {s}", .{
                        if (f.kind.len > 0) f.kind else "provider error",
                        if (f.message.len > 0) f.message else "no detail",
                    }) catch null;
                },
                .other => {},
            }
        }

        if (failure) |f| {
            self.setLastError(f);
            self.log_fmt(.err, "[STREAM] opencode CLI reported {s}", .{f});
            return error.ApiError;
        }

        const exited_zero = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_zero) {
            const detail = opencode_mod.describeRunFailure(
                allocator,
                binary,
                self.model,
                result.stderr,
            ) catch return error.OutOfMemory;
            defer allocator.free(detail);
            self.setLastError(detail);
            self.log_fmt(.err, "[STREAM] {s}", .{detail});
            return error.ApiError;
        }

        if (content.items.len == 0) {
            const detail = opencode_mod.describeEmptyReply(allocator, self.model) catch return error.OutOfMemory;
            defer allocator.free(detail);
            self.setLastError(detail);
            self.log_fmt(.err, "[STREAM] {s}", .{detail});
            return error.NoChoices;
        }

        usage.total_tokens = usage.prompt_tokens + usage.completion_tokens;
        const billed_input = usage.prompt_tokens + usage.cache_read_input_tokens;
        self.log_fmt(.info, "[STREAM] opencode usage prompt={} cache_read={} cache_hit={d:.1}% (n/a when 0: the CLI sent no step_finish)", .{
            usage.prompt_tokens,
            usage.cache_read_input_tokens,
            if (billed_input > 0) @as(f64, @floatFromInt(usage.cache_read_input_tokens)) / @as(f64, @floatFromInt(billed_input)) * 100.0 else 0.0,
        });
        const finished = finish orelse .stop;
        callback(ctx, .{ .finish_reason = finished, .usage = usage });
        callback(ctx, .{ .done = true });
        self.log_fmt(.info, "[STREAM] opencode CLI complete model={s} prompt={} completion={} cli_tool_calls={} reasoning_bytes={}", .{
            self.model, usage.prompt_tokens, usage.completion_tokens, cli_calls.items.len, reasoning.items.len,
        });

        return .{
            .allocator = allocator,
            .content = content.toOwnedSlice(allocator) catch return error.OutOfMemory,
            .reasoning_content = if (reasoning.items.len > 0) reasoning.toOwnedSlice(allocator) catch return error.OutOfMemory else null,
            .tool_calls = null,
            .cli_tool_calls = if (cli_calls.items.len > 0) cli_calls.toOwnedSlice(allocator) catch return error.OutOfMemory else null,
            .finish_reason = finished,
            .usage = usage,
        };
    }

    pub fn deinit(self: *Agent) void {
        if (self.last_error_message) |msg| {
            self.allocator.free(msg);
            self.last_error_message = null;
        }
        if (self.fallback_url) |url| {
            self.allocator.free(url);
            self.fallback_url = null;
        }
        self.client.deinit();
    }
};
