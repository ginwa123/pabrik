//! Wire test: a provider that REFUSES the request body is reported once, never retried ten times (live 2026-12-08, subq-savant).

const std = @import("std");
const testing = std.testing;
const harness = @import("harness.zig");
const Harness = harness.Harness;
const gpa = testing.allocator;
const io = testing.io;

const Io = std.Io;

/// The refusal the gateway wraps around the upstream validator's error, verbatim.
const REJECTION_BODY =
    "{\"error\":{\"message\":\"Upstream request failed: [validation_error] Validation failed: " ++
    "input/5/output: must be string; input/5/output: must be array; " ++
    "input/5/output: must match a schema in anyOf\",\"type\":\"server_error\",\"param\":null,\"code\":\"upstream_error\"}}";

/// What the stub answers: a status code and a body.
const Reply = struct {
    status: []const u8,
    content_type: []const u8,
    body: []const u8,
};

/// A minimal Responses-API transcript: one text delta, then `completed` (which pabrik reads as `finish_reason=stop`).
const RESPONSES_SSE =
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hello from responses\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]," ++
    "\"usage\":{\"input_tokens\":10,\"output_tokens\":5,\"total_tokens\":15}}}\n\n";

/// A stub upstream that answers every request with the same reply, counting what it saw.
const Stub = struct {
    io: Io,
    port: u16,
    server: Io.net.Server,
    thread: std.Thread,
    reply: Reply,
    /// When set, requests whose path ends in `/responses` get this reply instead of `reply`.
    responses_reply: ?Reply = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// Guards the counters; the serve thread increments while the test reads.
    mutex: Io.Mutex = .init,
    seen: usize = 0,
    responses_seen: usize = 0,

    fn requestCount(self: *Stub) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.seen;
    }

    fn responsesCount(self: *Stub) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.responses_seen;
    }
};

fn startStub(stub: *Stub) !void {
    stub.port = try harness.findFreePortRandom(gpa);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(stub.port) };
    stub.server = try addr.listen(io, .{ .reuse_address = true });
    errdefer stub.server.deinit(io);
    stub.thread = try std.Thread.spawn(.{}, serveStub, .{stub});
}

/// Wake the blocked `accept`, join, and release.
fn stopStub(stub: *Stub) void {
    stub.stop.store(true, .release);

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(stub.port) };
    if (addr.connect(stub.io, .{ .mode = .stream })) |conn| {
        var c = conn;
        c.close(stub.io);
    } else |_| {}

    stub.thread.join();
    stub.server.deinit(io);
}

fn serveStub(stub: *Stub) void {
    while (!stub.stop.load(.acquire)) {
        var stream = stub.server.accept(stub.io) catch break;
        defer stream.close(stub.io);
        if (stub.stop.load(.acquire)) break;
        handleRequest(stub, stream) catch {};
    }
}

/// Drain the request (head + body), count it, answer with the stub's reply.
fn handleRequest(stub: *Stub, stream: Io.net.Stream) !void {
    var rbuf: [16 * 1024]u8 = undefined;
    var sr = stream.reader(stub.io, &rbuf);
    const r = &sr.interface;

    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);

    var head_len: usize = 0;
    while (head_len == 0) {
        r.fill(1) catch break;
        const b = r.buffered();
        if (b.len == 0) break;
        try acc.appendSlice(gpa, b);
        r.toss(b.len);
        if (std.mem.indexOf(u8, acc.items, "\r\n\r\n")) |delimiter| head_len = delimiter + 4;
    }
    if (head_len == 0) return;

    // Bytes already buffered past the head are the START of the body, not extra: counting them again blocks the answer.
    const buffered_body = acc.items.len - head_len;
    var remaining = contentLength(acc.items) -| buffered_body;
    while (remaining > 0) {
        r.fill(1) catch break;
        const b = r.buffered();
        if (b.len == 0) break;
        const take = @min(b.len, remaining);
        remaining -= take;
        r.toss(take);
    }

    // The request line carries the path: `/responses` gets its own reply when the stub has one.
    const wants_responses = stub.responses_reply != null and std.mem.indexOf(u8, acc.items, "/responses") != null;
    const reply = if (wants_responses) stub.responses_reply.? else stub.reply;

    stub.mutex.lockUncancelable(stub.io);
    stub.seen += 1;
    if (wants_responses) stub.responses_seen += 1;
    stub.mutex.unlock(stub.io);

    const response = try std.fmt.allocPrint(
        gpa,
        "HTTP/1.1 {s}\r\n" ++
            "Content-Type: {s}\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "{s}",
        .{ reply.status, reply.content_type, reply.body.len, reply.body },
    );
    defer gpa.free(response);

    var wbuf: [8 * 1024]u8 = undefined;
    var sw = stream.writer(stub.io, &wbuf);
    try sw.interface.writeAll(response);
    try sw.interface.flush();
}

fn contentLength(head: []const u8) usize {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
    }
    return 0;
}

/// Write `config.json` into the harness tempdir pointing at the stub.
fn writeStubProfile(h: *Harness, stub_port: u16) !void {
    const dir = try std.fs.path.join(gpa, &.{ h.temp_dir, ".config", "pabrik" });
    defer gpa.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);

    const base_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1/chat/completions", .{stub_port});
    defer gpa.free(base_url);

    const body = try std.fmt.allocPrint(gpa,
        \\{{"profiles_models":{{"stub":{{"model":"stub-model","base_url":"{s}","api_key":"stub-key-not-real"}}}},"selected_profile_model":"stub"}}
    , .{base_url});
    defer gpa.free(body);

    const file_path = try std.fs.path.join(gpa, &.{ dir, "config.json" });
    defer gpa.free(file_path);
    var f = try std.Io.Dir.cwd().createFile(io, file_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, body);
}

/// Read the run's log file, or an empty string when the run never wrote one.
fn readLog(h: *Harness) ![]u8 {
    const path = try std.fs.path.join(gpa, &.{ h.temp_dir, "run.log" });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024)) catch try gpa.dupe(u8, "");
}

/// Drive one turn against the stub, then assert the refusal was reported once and not retried.
fn expectRefusedOnce(stub: *Stub, label: []const u8) !void {
    var h = try Harness.boot(io, gpa, .{});
    defer h.deinit(io) catch |err| std.debug.print("teardown: {s}\n", .{@errorName(err)});

    try writeStubProfile(&h, stub.port);

    // An absolute log path: the child keeps the test process's cwd, which is the repo root.
    const log_path = try std.fs.path.join(gpa, &.{ h.temp_dir, "run.log" });
    defer gpa.free(log_path);

    // A short deadline: the loop stops on the refusal, so the turn must not run to the wait.
    var result = try harness.runPabrikCommand(io, gpa, h.temp_dir, &.{
        "headless", "run", "say hi", "--timeout-ms", "8000", "--log-file", log_path,
    }, 60_000);
    defer result.deinit(gpa);

    // Two calls at most, each allowed one try on the /responses sibling: a retry storm shows up as eleven.
    const sent = stub.requestCount();
    if (sent < 1 or sent > 4) {
        std.debug.print(
            "{s}: the upstream saw {d} request(s) — a refused body must not be retried\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n",
            .{ label, sent, result.stdout, result.stderr },
        );
        return error.TestUnexpectedResult;
    }

    // A refusal is a failed turn: the process must not report success.
    if (result.exit_code == 0) {
        std.debug.print("{s}: exit code 0 despite the provider's refusal\n{s}\n", .{ label, result.stdout });
        return error.TestUnexpectedResult;
    }

    const log = try readLog(&h);
    defer gpa.free(log);

    for ([_][]const u8{ "ProviderRejectedRequest", "the provider rejected this request", "retrying cannot help", "input/5/output" }) |needle| {
        if (std.mem.indexOf(u8, log, needle) == null) {
            std.debug.print("{s}: the log never says {s}\n--- log ---\n{s}\n", .{ label, needle, log });
            return error.TestUnexpectedResult;
        }
    }

    // Exactly one verdict, and no retry announcement: the refusal is deterministic.
    if (std.mem.count(u8, log, "ProviderRejectedRequest: not retrying") != 1) {
        std.debug.print("{s}: expected one refusal verdict, got a different count\n--- log ---\n{s}\n", .{ label, log });
        return error.TestUnexpectedResult;
    }
    if (std.mem.indexOf(u8, log, "[Retry ") != null) {
        std.debug.print("{s}: the workflow announced a retry for a refused body\n--- log ---\n{s}\n", .{ label, log });
        return error.TestUnexpectedResult;
    }
}

// The gateway answers 400 with the upstream validator's error: one attempt, then the reason.
test "a 400 provider rejection is reported once and never retried" {
    try harness.requirePabrikBin(io, gpa);

    var stub: Stub = .{
        .io = io,
        .port = 0,
        .server = undefined,
        .thread = undefined,
        .reply = .{ .status = "400 Bad Request", .content_type = "application/json", .body = REJECTION_BODY },
    };
    try startStub(&stub);
    defer stopStub(&stub);

    try expectRefusedOnce(&stub, "400");
}

// The gateway wraps the same refusal in a 200 stream body with no chunks: still one attempt.
test "a rejection wrapped in a 200 stream body is reported once and never retried" {
    try harness.requirePabrikBin(io, gpa);

    var stub: Stub = .{
        .io = io,
        .port = 0,
        .server = undefined,
        .thread = undefined,
        .reply = .{ .status = "200 OK", .content_type = "application/json", .body = REJECTION_BODY },
    };
    try startStub(&stub);
    defer stopStub(&stub);

    try expectRefusedOnce(&stub, "200-stream");
}

// The headline: the same agent, the same model, no config edit — the turn lands on the route that works.
test "a chat/completions refusal continues this turn on the sibling /responses route" {
    try harness.requirePabrikBin(io, gpa);

    var stub: Stub = .{
        .io = io,
        .port = 0,
        .server = undefined,
        .thread = undefined,
        .reply = .{ .status = "400 Bad Request", .content_type = "application/json", .body = REJECTION_BODY },
        .responses_reply = .{ .status = "200 OK", .content_type = "text/event-stream", .body = RESPONSES_SSE },
    };
    try startStub(&stub);
    defer stopStub(&stub);

    var h = try Harness.boot(io, gpa, .{});
    defer h.deinit(io) catch |err| std.debug.print("teardown: {s}\n", .{@errorName(err)});

    try writeStubProfile(&h, stub.port);

    var result = try harness.runPabrikCommand(io, gpa, h.temp_dir, &.{
        "headless", "run", "say hi", "--timeout-ms", "30000",
    }, 60_000);
    defer result.deinit(gpa);

    if (result.exit_code != 0) {
        std.debug.print("the fallback turn failed (exit {?d})\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{ result.exit_code, result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }

    var doc = std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{}) catch {
        std.debug.print("stdout is not JSON:\n{s}\n", .{result.stdout});
        return error.TestUnexpectedResult;
    };
    defer doc.deinit();
    const assistant = doc.value.object.get("assistant") orelse return error.TestUnexpectedResult;
    if (std.mem.indexOf(u8, assistant.string, "hello from responses") == null) {
        std.debug.print("the turn did not land on the Responses route, assistant: {s}\n", .{assistant.string});
        return error.TestUnexpectedResult;
    }

    // The chat route is tried at most twice (once per call before the pair is remembered), and never instead of the working one.
    try testing.expect(stub.requestCount() >= 2);
    try testing.expect(stub.responsesCount() >= 1);
    try testing.expect(stub.requestCount() - stub.responsesCount() <= 2);
}
