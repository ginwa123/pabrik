//! Wire test: the model asks for `read_image` on a local PNG and the next
//! request carries the picture.
//!
//! The stub plays the model: the first turn it requests `read_image`, after
//! that it answers text. The load-bearing assertion is on the SECOND recorded
//! request body: the tool result is there, and the image follows it as an
//! `image_url` part in a user message (OpenAI chat style).

const std = @import("std");
const testing = std.testing;
const harness = @import("harness.zig");
const Harness = harness.Harness;

const gpa = testing.allocator;
const io = testing.io;

const Io = std.Io;

const TOOL_CALL_ID = "call_read_image_1";

/// A valid 1x1 RGBA PNG.
const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0dIDATx\x9cc\xf8\xcf\xc0\xf0\x1f\x00\x05\x05\x02\x00\x9d\x9d\x3e\x1e\x00\x00\x00\x00IEND\xaeB`\x82";

/// Cap on the recorded request body.
const MAX_BODY_BYTES = 4 << 20;

/// One recorded upstream request body. Owned by the Stub.
const Recorded = struct {
    body: []u8,

    fn deinit(self: *Recorded) void {
        gpa.free(self.body);
    }
};

/// A stateful OpenAI-shaped SSE upstream that records request BODIES.
const Stub = struct {
    io: Io,
    port: u16,
    server: Io.net.Server,
    thread: std.Thread,
    stop: std.atomic.Value(bool) = .init(false),
    tool_call_served: std.atomic.Value(bool) = .init(false),
    /// The tree the stubbed model tells read_image to work in.
    cwd: []const u8 = "",
    /// Guards `reqs`; the serve thread appends while the test reads.
    mutex: Io.Mutex = .init,
    reqs: std.ArrayList(Recorded) = .empty,

    fn start(stub: *Stub, cwd: []const u8) !void {
        stub.port = try harness.findFreePortRandom(gpa);
        stub.cwd = try gpa.dupe(u8, cwd);
        errdefer gpa.free(stub.cwd);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(stub.port) };
        stub.server = try addr.listen(io, .{ .reuse_address = true });
        errdefer stub.server.deinit(io);
        stub.thread = try std.Thread.spawn(.{}, serve, .{stub});
    }

    /// Wake the blocked `accept`, join, and free.
    fn deinit(self: *Stub) void {
        self.stop.store(true, .release);

        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (addr.connect(self.io, .{ .mode = .stream })) |conn| {
            var c = conn;
            c.close(self.io);
        } else |_| {}

        self.thread.join();
        self.server.deinit(self.io);
        gpa.free(self.cwd);
        for (self.reqs.items) |*r| r.deinit();
        self.reqs.deinit(gpa);
    }

    /// Copy every recorded body out. Owned by the caller.
    fn snapshot(self: *Stub) !std.ArrayList(Recorded) {
        var out: std.ArrayList(Recorded) = .empty;
        errdefer {
            for (out.items) |*r| r.deinit();
            out.deinit(gpa);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.reqs.items) |r| {
            try out.append(gpa, .{ .body = try gpa.dupe(u8, r.body) });
        }
        return out;
    }
};

fn serve(stub: *Stub) void {
    while (!stub.stop.load(.acquire)) {
        var stream = stub.server.accept(stub.io) catch break;
        defer stream.close(stub.io);
        if (stub.stop.load(.acquire)) break;
        handleRequest(stub, stream) catch {};
    }
}

/// The tool call, once, in reply to a request that advertises `read_image`;
/// after that (the request carrying the tool result) plain text.
fn shouldServeToolCall(stub: *Stub, body: []const u8) bool {
    // The real agent turn is the request carrying the user's message; other
    // upstream traffic (title/probe calls) must not consume the tool call.
    if (std.mem.indexOf(u8, body, "What is in ./test.png?") == null) return false;
    // Once the tool result is in the history, answer text.
    if (std.mem.indexOf(u8, body, TOOL_CALL_ID) != null) return false;
    if (std.mem.indexOf(u8, body, "read_image") == null) return false;
    if (std.mem.indexOf(u8, body, "\"tools\"") == null) return false;
    stub.tool_call_served.store(true, .release);
    return true;
}

fn toolCallSse(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const args_obj = try std.json.Stringify.valueAlloc(allocator, .{ .path = "./test.png", .cwd = cwd }, .{});
    defer allocator.free(args_obj);
    // `arguments` is a JSON STRING containing JSON, so the object is serialized twice.
    const args = try std.json.Stringify.valueAlloc(allocator, args_obj, .{});
    defer allocator.free(args);
    const sse = try std.fmt.allocPrint(
        allocator,
        "data: {{\"id\":\"chatcmpl-stub-toolcall\",\"object\":\"chat.completion.chunk\",\"model\":\"stub-model\",\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{{\"index\":0,\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"read_image\",\"arguments\":{s}}}}}]}},\"finish_reason\":null}}]}}\n\n" ++
            "data: {{\"id\":\"chatcmpl-stub-toolcall\",\"object\":\"chat.completion.chunk\",\"model\":\"stub-model\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{ TOOL_CALL_ID, args },
    );
    return sse;
}

const text_sse =
    "data: {\"id\":\"chatcmpl-stub-text\",\"object\":\"chat.completion.chunk\",\"model\":\"stub-model\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"the image is a 1x1 png\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-stub-text\",\"object\":\"chat.completion.chunk\",\"model\":\"stub-model\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn handleRequest(stub: *Stub, stream: Io.net.Stream) !void {
    var rbuf: [64 * 1024]u8 = undefined;
    var sr = stream.reader(stub.io, &rbuf);
    const r = &sr.interface;

    var head_acc: Io.Writer.Allocating = .init(gpa);
    defer head_acc.deinit();
    var head_len: usize = 0;
    while (head_len == 0) {
        r.fill(1) catch break;
        const b = r.buffered();
        if (b.len == 0) break;
        head_acc.writer.writeAll(b) catch break;
        r.toss(b.len);
        if (head_acc.written().len > MAX_BODY_BYTES) break;
        if (std.mem.indexOf(u8, head_acc.written(), "\r\n\r\n")) |i| head_len = i + 4;
    }
    if (head_len == 0) return;

    var body_acc: Io.Writer.Allocating = .init(gpa);
    defer body_acc.deinit();
    var remaining = contentLength(head_acc.written()[0..head_len]);
    if (head_acc.written().len > head_len) {
        const already = head_acc.written()[head_len..];
        try body_acc.writer.writeAll(already);
        remaining -|= already.len;
    }
    while (remaining > 0) {
        r.fill(1) catch break;
        const b = r.buffered();
        if (b.len == 0) break;
        const take = @min(b.len, remaining);
        try body_acc.writer.writeAll(b[0..take]);
        r.toss(take);
        remaining -= take;
    }

    const body = body_acc.written();
    const serve_tool_call = shouldServeToolCall(stub, body);

    {
        stub.mutex.lockUncancelable(stub.io);
        defer stub.mutex.unlock(stub.io);
        try stub.reqs.append(gpa, .{ .body = try gpa.dupe(u8, body) });
    }

    const sse: []const u8 = if (serve_tool_call) try toolCallSse(gpa, stub.cwd) else text_sse;
    defer if (serve_tool_call) gpa.free(sse);
    const response = try std.fmt.allocPrint(
        gpa,
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "{s}",
        .{ sse.len, sse },
    );
    defer gpa.free(response);

    var wbuf: [8 * 1024]u8 = undefined;
    var sw = stream.writer(stub.io, &wbuf);
    try sw.interface.writeAll(response);
    try sw.interface.flush();
}

fn contentLength(head: []const u8) usize {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    _ = it.next(); // request line
    while (it.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
    }
    return 0;
}

// Polling

const POLL_BUDGET_MS: i64 = 60_000;
const POLL_INTERVAL_MS: i64 = 500;

/// Poll `GET /api/llm/session/<id>/messages` until an assistant message with content lands.
fn waitForAssistantReply(h: *Harness, session_id: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(gpa, "/api/llm/session/{s}/messages", .{session_id});
    defer gpa.free(path);

    const params = [_]Harness.Param{
        .{ .name = "sort_by", .value = "created_at" },
        .{ .name = "direction", .value = "asc" },
        .{ .name = "limit", .value = "100" },
    };

    const deadline = Io.Timestamp.now(io, .awake).toMilliseconds() + POLL_BUDGET_MS;
    while (Io.Timestamp.now(io, .awake).toMilliseconds() < deadline) {
        // Before the session row is committed the endpoint can 4xx or answer
        // with an empty body; that is "not yet", not a failure.
        // The API gzips JSON by default; the harness client does not decompress,
        // so ask for the identity encoding.
        var r = h.http(io, .GET, path, .{
            .params = &params,
            .expect = &.{200},
            .extra_headers = &.{.{ .name = "accept-encoding", .value = "identity" }},
        }) catch {
            pollNap(deadline);
            continue;
        };
        defer r.deinit();

        var doc = r.json() catch {
            pollNap(deadline);
            continue;
        };
        defer doc.deinit();

        const messages = doc.array("messages") orelse return error.TestUnexpectedResult;
        for (messages.items) |m| {
            if (m != .object) continue;
            const role = m.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "assistant")) continue;
            const content = m.object.get("content") orelse continue;
            if (content != .string or content.string.len == 0) continue;
            return gpa.dupe(u8, content.string);
        }

        pollNap(deadline);
    }
    std.debug.print("no assistant reply within {d}ms\n", .{POLL_BUDGET_MS});
    return error.TestUnexpectedResult;
}

/// Sleep the poll interval, capped by what is left of the budget.
fn pollNap(deadline: i64) void {
    const remaining = deadline - Io.Timestamp.now(io, .awake).toMilliseconds();
    if (remaining > 0) {
        const nap = @min(remaining, POLL_INTERVAL_MS);
        Io.sleep(io, .fromMilliseconds(nap), .awake) catch {};
    }
}

/// Install an openai profile pointing at the stub and run one read_image turn.
fn runTurn(h: *Harness, stub: *Stub, session_id: []const u8, ws: []const u8) ![]u8 {
    const stub_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1/chat/completions", .{stub.port});
    defer gpa.free(stub_url);

    // Mirrors the pabrik_config PUT shape.
    const cfg_body = try std.fmt.allocPrint(gpa,
        \\{{"api_endpoint":"{s}","api_key":"sk-openai-test","model":"stub-model","url_style":"openai","profiles":{{"img-stub":{{"model":"stub-model","base_url":"{s}","api_key":"sk-openai-test","url_style":"openai"}}}},"active_profile":"img-stub"}}
    , .{ stub_url, stub_url });
    defer gpa.free(cfg_body);
    {
        var r = try h.http(io, .PUT, "/api/config/pabrik", .{ .json_body = cfg_body, .expect = &.{200} });
        defer r.deinit();
    }

    const session_body = try std.json.Stringify.valueAlloc(gpa, .{
        .session_id = session_id,
        .queue_message = "What is in ./test.png?",
        .cwd_session = ws,
        .allowed_tools = "read_image",
        .image_urls = "",
        .selected_profile_model = "img-stub",
        .is_auto_retry_until_stop = "",
    }, .{});
    defer gpa.free(session_body);
    {
        // The worker runs in the background, so a 500 can still be a healthy
        // boot with a failed turn that the poll below reports on.
        var r = try h.http(io, .POST, "/api/llm/session", .{ .json_body = session_body, .expect = &.{ 200, 201, 500 } });
        defer r.deinit();
    }

    return waitForAssistantReply(h, session_id);
}

test "read_image: the model calls it and the next request carries the picture" {
    try harness.requirePabrikBin(io, gpa);

    // Registered FIRST so it runs LAST: the recorded bodies are read by the
    // assertions, and the serve thread must outlive the harness teardown.
    var stub: Stub = .{ .io = io, .port = 0, .server = undefined, .thread = undefined };

    var h = try Harness.boot(io, gpa, .{ .stub_llm_profile = true });
    defer h.deinit(io) catch |err| std.debug.print("teardown: {s}\n", .{@errorName(err)});

    const ws = try harness.harnessPath(gpa, h.temp_dir, &.{"read-image-ws"});
    defer gpa.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    try stub.start(ws);
    defer stub.deinit();
    {
        const img = try std.fs.path.join(gpa, &.{ ws, "test.png" });
        defer gpa.free(img);
        var f = try std.Io.Dir.cwd().createFile(io, img, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, tiny_png);
    }

    const session_id = try std.fmt.allocPrint(gpa, "sess_read_image_{d}", .{
        Io.Timestamp.now(io, .real).toSeconds(),
    });
    defer gpa.free(session_id);

    const assistant_text = try runTurn(&h, &stub, session_id, ws);
    defer gpa.free(assistant_text);
    try testing.expect(std.mem.indexOf(u8, assistant_text, "the image is a 1x1 png") != null);

    if (!stub.tool_call_served.load(.acquire)) {
        std.debug.print("the stub never served the read_image tool call, so this run proved nothing\n", .{});
        return error.TestUnexpectedResult;
    }

    var seen = try stub.snapshot();
    defer {
        for (seen.items) |*r| r.deinit();
        seen.deinit(gpa);
    }

    // Some upstream traffic (title/probe calls) is not the agent turn, so scan
    // every recorded body for the one that carries THIS tool result back.
    var saw_tool = false;
    var saw_image = false;
    for (seen.items) |recorded| {
        if (std.mem.indexOf(u8, recorded.body, TOOL_CALL_ID) == null) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, recorded.body, .{});
        defer parsed.deinit();
        const messages = parsed.value.object.get("messages").?.array;

        for (messages.items, 0..) |m, i| {
            if (m != .object) continue;
            const role = m.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "tool")) continue;
            const id = m.object.get("tool_call_id") orelse continue;
            if (id != .string or !std.mem.eql(u8, id.string, TOOL_CALL_ID)) continue;
            saw_tool = true;

            // The base64 never appears in the tool's text result.
            const tool_content = m.object.get("content").?.string;
            try testing.expect(std.mem.indexOf(u8, tool_content, "base64") == null);
            try testing.expect(std.mem.indexOf(u8, tool_content, "image/png") != null);

            // The picture rides in the message right after the tool result, image-only.
            if (i + 1 >= messages.items.len) return error.TestUnexpectedResult;
            const next = messages.items[i + 1];
            if (next != .object) return error.TestUnexpectedResult;
            try testing.expectEqualStrings("user", next.object.get("role").?.string);
            const content = next.object.get("content").?.array;
            try testing.expectEqual(@as(usize, 1), content.items.len);
            try testing.expectEqualStrings("image_url", content.items[0].object.get("type").?.string);
            const url = content.items[0].object.get("image_url").?.object.get("url").?.string;
            try testing.expect(std.mem.startsWith(u8, url, "data:image/png;base64,"));
            saw_image = true;
        }
    }
    try testing.expect(saw_tool);
    try testing.expect(saw_image);
}
