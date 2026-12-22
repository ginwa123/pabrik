//! Transport tests, reaching it the way a consumer does: through the package root.

const std = @import("std");
const testing = std.testing;
const llm = @import("root.zig");
const Agent = llm.Agent;
const AgentMessage = llm.AgentMessage;
const AgentTool = llm.AgentTool;
const AgentCall = llm.AgentCall;
const StreamChunk = llm.StreamChunk;
const FinishReason = llm.FinishReason;
const host_fixture = @import("host_fixture.zig");
const open_descriptors = @import("open_descriptors.zig");

const expectCallStreaming = std.testing.expect;
const expectEqualCallStreaming = std.testing.expectEqual;
const expectErrorCallStreaming = std.testing.expectError;
const expectEqualStringsCallStreaming = std.testing.expectEqualStrings;
const testing_allocatorCallStreaming = std.testing.allocator;

const ChunkCounter = struct {
    seen: usize = 0,

    fn callback(ctx: ?*anyopaque, _: StreamChunk) void {
        if (ctx == null) return;
        const self: *ChunkCounter = @ptrCast(@alignCast(ctx.?));
        self.seen += 1;
    }
};

fn noopCallback(_: ?*anyopaque, _: StreamChunk) void {}

fn makeCall() AgentCall {
    // A non-empty turn: the opencode backend refuses an empty prompt.
    return .{ .tools = &.{}, .messages = &.{.{ .role = .user, .content = "hello" }} };
}

test "callStreaming with opencode backend streams the CLI reply and its usage" {
    const gpa = testing_allocatorCallStreaming;
    var fx = try host_fixture.Fixture.init(gpa);
    defer fx.deinit();
    const events =
        \\{"type":"step_start","part":{"type":"step-start"}}
        \\{"type":"text","part":{"type":"text","text":"PONG"}}
        \\{"type":"step_finish","part":{"reason":"stop","tokens":{"input":7,"output":3,"reasoning":1,"cache":{"read":11}}}}
        \\
    ;
    const prog = try fx.writeProgram("opencode", .{ .stdout = events });
    defer gpa.free(prog);

    var a = Agent.init(gpa, std.testing.io);
    defer a.deinit();
    a.model = "opencode/beam-free";
    a.backend = "opencode";
    a.opencode_binary = prog;

    var chunks = ChunkCounter{};
    var resp = try a.callStreaming(makeCall(), &chunks, ChunkCounter.callback);
    defer resp.deinit();

    try expectEqualStringsCallStreaming("PONG", resp.content.?);
    try expectEqualCallStreaming(@as(usize, 7), resp.usage.prompt_tokens);
    try expectEqualCallStreaming(@as(usize, 3), resp.usage.completion_tokens);
    try expectEqualCallStreaming(@as(usize, 11), resp.usage.cache_read_input_tokens);
    try expectEqualCallStreaming(@as(usize, 10), resp.usage.total_tokens);
    try expectEqualCallStreaming(FinishReason.stop, resp.finish_reason.?);
    try expectCallStreaming(resp.tool_calls == null);
    try expectCallStreaming(chunks.seen >= 3);
}

test "callStreaming with opencode backend runs the CLI with no prompt on its command line" {
    const gpa = testing_allocatorCallStreaming;
    var fx = try host_fixture.Fixture.init(gpa);
    defer fx.deinit();
    const argv_path = try std.fmt.allocPrint(gpa, "{s}/argv.txt", .{fx.root});
    defer gpa.free(argv_path);
    const prog = try fx.writeProgram("opencode", .{
        .stdout = "{\"type\":\"text\",\"part\":{\"text\":\"read it\"}}\n",
        .argv_file = argv_path,
    });
    defer gpa.free(prog);

    var a = Agent.init(gpa, std.testing.io);
    defer a.deinit();
    a.model = "opencode/beam-free";
    a.backend = "opencode";
    a.opencode_binary = prog;

    var resp = try a.callStreaming(.{
        .tools = &.{},
        .messages = &.{
            .{ .role = .system, .content = "You are Pabrik." },
            .{ .role = .user, .content = "what is this?" },
        },
    }, null, noopCallback);
    defer resp.deinit();

    try expectEqualStringsCallStreaming("read it", resp.content.?);

    const recorded = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, argv_path, gpa, .limited(64 * 1024));
    defer gpa.free(recorded);
    try expectCallStreaming(host_fixture.recordedArgvContainsSequence(recorded, &.{ "run", "--model", "opencode/beam-free" }));
    try expectCallStreaming(host_fixture.recordedArgvContainsSequence(recorded, &.{ "--format", "json" }));
    try expectCallStreaming(host_fixture.recordedArgvContains(recorded, "--auto"));
    try expectCallStreaming(std.mem.indexOf(u8, recorded, "You are Pabrik.") == null);
    try expectCallStreaming(std.mem.indexOf(u8, recorded, "what is this?") == null);
}

test "callStreaming with the claude-code backend refuses without a CLI" {
    var a = Agent.init(testing.allocator, std.testing.io);
    defer a.deinit();
    a.backend = "claude-code";
    const result = a.callStreaming(makeCall(), null, noopCallback);
    try expectErrorCallStreaming(error.ClaudeCodeNotWired, result);
    const detail = a.last_error_message orelse return error.MissingDetail;
    try expectCallStreaming(std.mem.indexOf(u8, detail, "claude-code") != null);
    try expectCallStreaming(std.mem.indexOf(u8, detail, "claude login") != null);
}

test "HttpOptions.idle_timeout_ms default stays above the TCP keepalive window" {
    const defaults = llm.HttpOptions{};
    try expectCallStreaming(defaults.idle_timeout_ms >= 30_000);
    try expectEqualCallStreaming(@as(u32, 180_000), defaults.idle_timeout_ms);
}

test "AgentMessage.deinit frees only what the message owns" {
    // A message with no owned slices must be a no-op, not a double free.
    const msg = AgentMessage{ .role = .user, .content = null };
    msg.deinit(testing.allocator);
}

test "a streaming turn leaks no descriptors" {
    const gpa = testing_allocatorCallStreaming;
    var fx = try host_fixture.Fixture.init(gpa);
    defer fx.deinit();
    const prog = try fx.writeProgram("opencode", .{ .stdout = "{\"type\":\"text\",\"part\":{\"text\":\"ok\"}}\n" });
    defer gpa.free(prog);

    var a = Agent.init(gpa, std.testing.io);
    defer a.deinit();
    a.model = "opencode/beam-free";
    a.backend = "opencode";
    a.opencode_binary = prog;

    // Warmup: the first turn absorbs one-time OS objects; a leak shows in the steady state.
    {
        var warm = try a.callStreaming(makeCall(), null, noopCallback);
        warm.deinit();
    }

    const handles_before = try open_descriptors.count();
    {
        var resp = try a.callStreaming(makeCall(), null, noopCallback);
        resp.deinit();
    }
    try expectEqualCallStreaming(handles_before, try open_descriptors.count());
}

test "AgentTool is reachable from the package root" {
    const tool = AgentTool{
        .type = "function",
        .function = .{
            .name = "noop",
            .description = "does nothing",
            .parameters = .{ .type = "object", .properties = &.{}, .required = &.{} },
        },
    };
    try testing.expectEqualStrings("function", tool.type);
}

test "a LogSink on the Agent receives the transport's diagnostics" {
    const Capture = struct {
        var seen: usize = 0;
        fn log(_: *anyopaque, _: llm.LogLevel, _: []const u8) void {
            seen += 1;
        }
    };
    var nothing: u8 = 0;
    var a = Agent.init(testing.allocator, std.testing.io);
    defer a.deinit();
    a.log_sink = .{ .ctx = &nothing, .log = Capture.log };
    a.log_msg(.info, "hello");
    try testing.expectEqual(@as(usize, 1), Capture.seen);
}
