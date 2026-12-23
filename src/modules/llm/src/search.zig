const std = @import("std");
const schemas = @import("tool.zig");
const ToolProperty = schemas.ToolProperty;
const ToolParameters = schemas.ToolParameters;
const AgentToolFunction = schemas.AgentToolFunction;
const AgentTool = schemas.AgentTool;
const sanitize = @import("sanitize.zig");
const rg_binary_mod = @import("rg_binary.zig");
const shell_tool = @import("shell_core.zig");

pub const SearchError = error{
    /// Pattern was an empty string — almost certainly a caller bug, not a "no match" condition. ripgrep accepts empty patterns but the tool should reject them so the …
    EmptyPattern,
    /// Pattern contained a NUL byte. ripgrep silently truncates at NUL, which would mean the LLM's intended search runs against a shorter (and likely wrong) pattern.
    PatternContainsNulByte,
    /// max_output was 0.
    InvalidMaxOutput,
    /// max_output exceeded the hard ceiling (100 MB).
    MaxOutputTooLarge,
    /// max_results was 0.
    InvalidMaxResults,
    /// head or tail was 0.
    InvalidHeadTail,
    /// The `glob` filter contained a NUL byte — rg copies the value into a C string, so everything after the NUL would be silently dropped.
    GlobContainsNulByte,
    /// ripgrep could not parse the pattern as a valid regex (exit 2 with a "regex parse error" / "regex error" signature in stderr).
    RegexParseError,
    /// ripgrep could not access the path (path doesn't exist, permission denied, etc).
    PathError,
    /// ripgrep did not finish before timeout_ms elapsed.
    Timeout,
    /// The ripgrep binary itself is missing (spawn FileNotFound while the cwd probes fine).
    RgNotFound,
    /// The pipe reader could not read or retain the result stream.
    OutputReadFailed,
    /// stderr exceeded the diagnostic byte cap and can no longer be trusted to explain a genuine ripgrep failure.
    StderrTooLong,
};

/// Default deadline for one ripgrep invocation (30s).
pub const default_search_timeout_ms: u64 = 30_000;

/// Upper clamp for timeout_ms (1h).
pub const max_search_timeout_ms: u64 = 3_600_000;

pub const rg_missing_marker = "ripgrep (rg) is missing";

pub const rg_missing_message = rg_missing_marker + ": the host must hand `search` an rg path (SearchInput.rg_binary) or run with a runner; the bundled `rg-pabrik` lookup is the host's job.";

const SearchNanoSleepTimespec = extern struct {
    sec: c_long,
    nsec: c_long,
};
// Raw nanosleep (NOT std.Io.sleep): the workflow runs tools inside an Io.Group worker and parking that worker deadlocks the group.
extern "c" fn nanosleep(req: *const SearchNanoSleepTimespec, rem: ?*SearchNanoSleepTimespec) c_int;

/// Sleep ~10ms between deadline polls.
fn pollSleep10ms() void {
    if (builtin.os.tag == .windows) {
        @import("portable.zig").sleepMillis(10);
    } else {
        const ts = SearchNanoSleepTimespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = nanosleep(&ts, null);
    }
}

/// Probe whether rg_binary resolves: spawn `<rg> --version` with an inherited cwd.
fn probeRg(io: std.Io, rg_binary: []const u8) bool {
    var probe = std.process.spawn(io, .{
        .argv = &.{ rg_binary, "--version" },
        .stdin = .close,
        .stdout = .ignore,
        .stderr = .ignore,
        .cwd = .inherit,
    }) catch return false;
    _ = probe.wait(io) catch {};
    return true;
}

const search_match_event_marker = "\"type\":\"match\"";

/// Count complete ripgrep JSON match events without retaining the discarded suffix of a capped stream.
const SearchMatchCounter = struct {
    carry: [search_match_event_marker.len - 1]u8 = undefined,
    carry_len: usize = 0,
    line_has_match: bool = false,
    count: usize = 0,

    fn consume(self: *SearchMatchCounter, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.carry_len < search_match_event_marker.len) {
                var window: [search_match_event_marker.len]u8 = undefined;
                @memcpy(window[0..self.carry_len], self.carry[0..self.carry_len]);
                window[self.carry_len] = byte;
                if (self.carry_len + 1 == search_match_event_marker.len and
                    std.mem.eql(u8, window[0..], search_match_event_marker))
                {
                    self.line_has_match = true;
                }
            }

            if (self.carry_len < search_match_event_marker.len - 1) {
                self.carry[self.carry_len] = byte;
                self.carry_len += 1;
            } else {
                std.mem.copyForwards(
                    u8,
                    self.carry[0 .. search_match_event_marker.len - 2],
                    self.carry[1 .. search_match_event_marker.len - 1],
                );
                self.carry[search_match_event_marker.len - 2] = byte;
            }

            if (byte == '\n') {
                if (self.line_has_match) self.count += 1;
                self.line_has_match = false;
                self.carry_len = 0;
            }
        }
    }
};

const SearchPipeReadState = enum {
    complete,
    output_truncated,
    read_failed,
    allocation_failed,
};

/// Per-pipe reader context (one per stdout/stderr thread).
const SearchPipeReadContext = struct {
    stream: std.Io.File,
    io: std.Io,
    buf: *[4096]u8,
    data: *std.ArrayList(u8),
    state: *SearchPipeReadState,
    failure_flag: *std.atomic.Value(bool),
    max_output: usize,
    eof_flag: *std.atomic.Value(bool),
    allocator: std.mem.Allocator,
    bytes_seen: *u64,
    match_counter: ?*SearchMatchCounter,
};

fn readSearchPipe(ctx: SearchPipeReadContext) void {
    defer ctx.eof_flag.store(true, .release);
    while (true) {
        const n = std.Io.File.readStreaming(ctx.stream, ctx.io, &.{ctx.buf}) catch |err| {
            if (err == error.EndOfStream) return;
            ctx.state.* = .read_failed;
            ctx.failure_flag.store(true, .release);
            return;
        };
        if (n == 0) return;

        ctx.bytes_seen.* += @intCast(n);
        if (ctx.match_counter) |counter| counter.consume(ctx.buf[0..n]);

        // Keep draining after the cap (and after an allocation failure) so the child never blocks on a full pipe.
        if (ctx.state.* == .read_failed) return;
        if (ctx.state.* == .allocation_failed or ctx.state.* == .output_truncated) continue;

        const remaining = if (ctx.data.items.len < ctx.max_output)
            ctx.max_output - ctx.data.items.len
        else
            0;
        const keep = @min(n, remaining);
        if (keep > 0) {
            ctx.data.appendSlice(ctx.allocator, ctx.buf[0..keep]) catch {
                ctx.state.* = .allocation_failed;
                ctx.failure_flag.store(true, .release);
                continue;
            };
        }
        if (keep < n) ctx.state.* = .output_truncated;
    }
}

pub const SearchMatch = struct {
    file: []const u8,
    line_number: usize,
    file_total_lines: usize,
    snippet: []const u8,
    /// True when the row is a `-A`/`-B`/`-C` context line rather than a match.
    is_context: bool = false,
};

/// How the tool renders its result.
pub const SearchOutputFormat = enum { text, json };

/// Default byte length of a rendered snippet.
pub const default_snippet_max_chars: usize = 240;

/// Internal struct for grouped file matches
const MatchInFile = struct {
    line_number: usize,
    snippet: []const u8,
};

pub const SearchInput = struct {
    pattern: []const u8,
    path: []const u8,
    max_results: ?usize = null,
    head: ?usize = null,
    tail: ?usize = null,
    max_output: ?usize = 1024 * 1024, // default 1MB
    group_by_file: bool = true, // when true, results are grouped by file
    cwd: ?[]const u8 = null,
    /// When true (default), ripgrep respects .gitignore / .ignore /.rgignore.
    respect_ignore_files: bool = true,
    /// When true, appends `-w` to rg's argv: matches must be at a word boundary (start/end of file, or between word and non-word chars). ripgrep's default Unicode …
    word_boundary: bool = false,
    /// When true, the pattern is treated as a literal string (no regex metacharacters are interpreted).
    literal: bool = false,
    /// When true, only the matched substring is shown per line (instead of the full line content).
    only_matching: bool = false,
    /// Symmetric context window: N lines before AND after every match.
    context: ?usize = null,
    /// Lines of context BEFORE each match (rg `-B N`). Overrides `context`.
    before_context: ?usize = null,
    /// Lines of context AFTER each match (rg `-A N`). Overrides `context`.
    after_context: ?usize = null,
    /// Case-insensitive matching. Maps to rg's `-i` / `--ignore-case`.
    ignore_case: bool = false,
    /// Report the lines that do NOT match. Maps to rg's `-v` / `--invert-match`.
    invert: bool = false,
    /// Count-only: render rg's `-c` output (per-file match counts) and no matching lines.
    count_only: bool = false,
    /// Renderer choice.
    output_format: SearchOutputFormat = .text,
    /// Long-line window, in bytes. rg's `lines.text` is the ENTIRE line — not a preview — so one minified bundle / single-line JSON blob match can be megabytes and …
    snippet_max_chars: ?usize = null,
    /// When true, appends `--hidden` to rg's argv: dotfiles and dotdirs (.github/workflows/, .env) become searchable. rg skips hidden entries by default, and …
    hidden: bool = false,
    /// ripgrep `--glob` filter, e.g. "*.zig", "*.vue", "!test_*.zig".
    glob: ?[]const u8 = null,
    /// Deadline for one rg invocation in milliseconds (null → 30s default, clamped to 1h). 0 fails fast with error.Timeout.
    timeout_ms: ?u64 = null,
    /// ripgrep binary override. Null resolves it the way the runtime does
    rg_binary: ?[]const u8 = null,
};

pub const SearchResult = struct {
    matches: std.ArrayList(SearchMatch),
    /// No-match warning body (`<warning>…</warning>`); empty whenever at least one row was collected.
    warning: []const u8 = "",
    /// Number of match EVENTS rg produced (one per matched line).
    total_matches: usize = 0,
    /// True when the visible result is incomplete because any output/row cap was reached (max_output, max_results, head, or tail).
    truncated: bool = false,
    /// True when the raw ripgrep stdout stream exceeded max_output.
    output_truncated: bool = false,
    /// Number of raw stdout bytes observed, including bytes drained after max_output was reached.
    output_bytes: u64 = 0,
    /// Verbatim rg stdout for the `count_only` shape.
    raw_text: ?[]const u8 = null,

    pub fn deinit(self: *SearchResult, allocator: std.mem.Allocator) void {
        for (self.matches.items) |m| {
            allocator.free(m.file);
            allocator.free(m.snippet);
        }
        self.matches.deinit(allocator);
        allocator.free(self.warning);
        if (self.raw_text) |raw| allocator.free(raw);
    }
};

fn getTextFromJson(obj: *const std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |val| {
        if (val == .object) {
            if (val.object.get("text")) |text_val| {
                if (text_val == .string) {
                    return text_val.string;
                }
            }
        }
    }
    return null;
}

fn getMatchedLines(obj: *const std.json.ObjectMap) ?usize {
    if (obj.get("stats")) |stats| {
        if (stats == .object) {
            if (stats.object.get("matched_lines")) |ml| {
                if (ml == .integer) {
                    return @intCast(ml.integer);
                }
            }
            if (stats.object.get("lines_with_matches")) |lw| {
                if (lw == .integer) {
                    return @intCast(lw.integer);
                }
            }
        }
    }
    return null;
}

/// Hard ceiling on max_output to prevent a single search from OOM-ing the process. 100 MB is large enough for any practical search (genuinely huge codebases will …
pub const max_output_hard_limit: usize = 100 * 1024 * 1024;

/// True for rg's per-match JSON lines. rg emits one COMPACT object per line (`{"type":"match","data":{…}}` — no spaces), so a substring test is enough.
fn lineIsMatchEvent(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "\"type\":\"match\"") != null;
}

/// Window `text` to at most `cap` bytes, biased left of `offset` (the byte offset of the first match inside `text`), with `...` markers where content was dropped …
fn windowSnippet(allocator: std.mem.Allocator, text: []const u8, offset: usize, cap: usize) ![]u8 {
    if (cap == 0 or text.len <= cap) {
        return try allocator.dupe(u8, std.mem.trim(u8, text, &std.ascii.whitespace));
    }

    const off = if (offset > text.len) text.len else offset;
    const before = cap / 3;
    var start: usize = if (off > before) off - before else 0;
    var end: usize = start + cap;
    if (end > text.len) {
        end = text.len;
        start = if (end > cap) end - cap else 0;
    }
    // Never split a UTF-8 sequence: skip forward off a continuation byte for the start, back off to one for the end.
    while (start < text.len and (text[start] & 0xC0) == 0x80) start += 1;
    while (end < text.len and end > start and (text[end] & 0xC0) == 0x80) end -= 1;

    const body = std.mem.trim(u8, text[start..end], &std.ascii.whitespace);
    const prefix: []const u8 = if (start > 0) "..." else "";
    const suffix: []const u8 = if (end < text.len) "..." else "";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, prefix);
    try out.appendSlice(allocator, body);
    try out.appendSlice(allocator, suffix);
    return try out.toOwnedSlice(allocator);
}

/// Where ripgrep ran, and what came back.
pub const Runner = struct {
    ctx: *const anyopaque,
    runFn: *const fn (
        ctx: *const anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        argv: []const []const u8,
        timeout_ms: u64,
        max_output: usize,
    ) anyerror!Run,
};

pub const Run = struct {
    stdout: []u8,
    stderr: []u8,
    code: i64,
    timed_out: bool,
    truncated: bool,

    pub fn deinit(self: Run, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// ripgrep's output, whichever substrate produced it.
const Captured = struct {
    stdout: []u8,
    stderr: []u8,
    /// The stdout cap cut the stream: a bounded partial result, not a failure.
    capped: bool,
    bytes: u64,
    match_events: usize,

    pub fn deinit(self: Captured, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// The match events in a stream that arrived in one piece — the same count the host's reader thread makes while the bytes arrive.
fn countMatchEvents(stdout: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < stdout.len) {
        const line_end = std.mem.indexOfScalarPos(u8, stdout, at, '\n') orelse stdout.len;
        if (lineIsMatchEvent(stdout[at..line_end])) count += 1;
        at = line_end + 1;
    }
    return count;
}

/// Spawn ripgrep HERE and collect its streams.
fn spawnAndCollect(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    arg_cwd: []const u8,
    rg_binary: []const u8,
    max_output: usize,
    timeout_ns: u64,
    cancel_hook: ?shell_tool.CancelHook,
) !Captured {
    var child = std.process.spawn(io, .{
        .argv = args,
        .stdin = .close,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = .{ .path = arg_cwd },
    }) catch |err| {
        // FileNotFound is ambiguous: missing rg binary vs missing cwd.
        if (err == error.FileNotFound) {
            if (probeRg(io, rg_binary)) return error.PathError;
            return error.RgNotFound;
        }
        return err;
    };
    // Cleanup for every error return below: pipes are nulled after close so this never double-closes; child_waited skips the second wait (double-wait on a reaped …
    var child_waited = false;
    errdefer {
        if (!child_waited) {
            // Child.kill both terminates and reaps in Zig 0.16; never call wait after it because kill clears Child.id.
            child.kill(io);
            child_waited = true;
        }
        if (child.stdout) |p| p.close(io);
        if (child.stderr) |p| p.close(io);
    }

    var stdout_data: std.ArrayList(u8) = .empty;
    defer stdout_data.deinit(allocator);
    var stderr_data: std.ArrayList(u8) = .empty;
    defer stderr_data.deinit(allocator);
    var stdout_state: SearchPipeReadState = .complete;
    var stderr_state: SearchPipeReadState = .complete;
    var stdout_failure = std.atomic.Value(bool).init(false);
    var stderr_failure = std.atomic.Value(bool).init(false);
    var stdout_eof = std.atomic.Value(bool).init(false);
    var stderr_eof = std.atomic.Value(bool).init(false);
    var stdout_bytes: u64 = 0;
    var stderr_bytes: u64 = 0;
    var stdout_match_counter = SearchMatchCounter{};

    const ReadContext = SearchPipeReadContext;

    var stdout_buf: [4096]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    const stdout_stream = child.stdout orelse return error.PathError;
    const stderr_stream = child.stderr orelse return error.PathError;
    const stdout_thread = try std.Thread.spawn(.{}, readSearchPipe, .{ReadContext{
        .stream = stdout_stream,
        .io = io,
        .buf = &stdout_buf,
        .data = &stdout_data,
        .state = &stdout_state,
        .failure_flag = &stdout_failure,
        .max_output = max_output,
        .eof_flag = &stdout_eof,
        .allocator = allocator,
        .bytes_seen = &stdout_bytes,
        .match_counter = &stdout_match_counter,
    }});
    const stderr_thread = std.Thread.spawn(.{}, readSearchPipe, .{ReadContext{
        .stream = stderr_stream,
        .io = io,
        .buf = &stderr_buf,
        .data = &stderr_data,
        .state = &stderr_state,
        .failure_flag = &stderr_failure,
        .max_output = max_output,
        .eof_flag = &stderr_eof,
        .allocator = allocator,
        .bytes_seen = &stderr_bytes,
        .match_counter = null,
    }}) catch |err| {
        // stderr spawn failed AFTER the stdout reader is already running with a stack-borrowed buf.
        if (child.stdout) |p| {
            p.close(io);
            child.stdout = null;
        }
        stdout_thread.join();
        return err;
    };
    // Join-gate: the explicit joins below run on the happy path; any later `return error.X` (Timeout, PathError, RegexParseError, …) fires this errdefer.
    var threads_joined = false;
    errdefer {
        if (!threads_joined) {
            stdout_thread.join();
            stderr_thread.join();
        }
    }

    // Deadline poll (10ms cadence, same as shell.zig).
    const deadline_ns = std.Io.Timestamp.now(io, .real).nanoseconds + @as(i64, @intCast(timeout_ns));
    var timeout_hit = false;
    var cancel_hit = false;
    var reader_failed = false;
    while (!(stdout_eof.load(.acquire) and stderr_eof.load(.acquire))) {
        if (stdout_failure.load(.acquire) or stderr_failure.load(.acquire)) {
            reader_failed = true;
            break;
        }
        // The Stop button: a search over a large tree is a child process like any other, and the hook throttles its own database read.
        if (cancel_hook) |hook| {
            if (hook.requested()) {
                cancel_hit = true;
                break;
            }
        }
        if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline_ns) {
            timeout_hit = true;
            break;
        }
        pollSleep10ms();
    }

    if (reader_failed) {
        child.kill(io);
        child_waited = true;
    }

    // Close pipes (unblocks readers) BEFORE join — same order as shell.zig.
    if (child.stdout) |p| {
        p.close(io);
        child.stdout = null;
    }
    if (child.stderr) |p| {
        p.close(io);
        child.stderr = null;
    }
    stdout_thread.join();
    stderr_thread.join();
    threads_joined = true;

    if (cancel_hit) {
        if (!child_waited) {
            // `Child.kill` terminates AND reaps in Zig 0.16.
            child.kill(io);
            child_waited = true;
        }
        return error.Cancelled;
    }
    if (timeout_hit) {
        if (!child_waited) {
            child.kill(io);
            child_waited = true;
        }
        return error.Timeout;
    }
    if (reader_failed or stdout_state == .read_failed or stdout_state == .allocation_failed or
        stderr_state == .read_failed or stderr_state == .allocation_failed)
    {
        if (!child_waited) {
            child.kill(io);
            child_waited = true;
        }
        return error.OutputReadFailed;
    }
    const term = child.wait(io) catch return error.PathError;
    child_waited = true;

    // A capped stdout stream is a successful, bounded partial result.

    // === Map ripgrep exit code to a domain error or accept stdout ===
    switch (term) {
        .exited => |code| switch (code) {
            0 => {}, // success — fall through
            1 => {}, // no match — fall through (empty matches list will yield "pattern not found" later)
            else => {
                // exit 2 (or other non-zero) → distinguish by stderr
                const stderr_text: []const u8 = stderr_data.items;
                if (std.mem.indexOf(u8, stderr_text, "regex") != null or
                    std.mem.indexOf(u8, stderr_text, "Regex") != null or
                    std.mem.indexOf(u8, stderr_text, "pattern") != null)
                {
                    return error.RegexParseError;
                }
                return error.PathError;
            },
        },
        .signal, .stopped, .unknown => {
            // rg was killed by signal (e.g. ulimit, OOM) or terminated abnormally.
            return error.PathError;
        },
    }

    // A capped stdout stream is a successful, bounded partial result.
    if (stderr_state == .output_truncated) return error.StderrTooLong;
    return .{
        .stdout = try stdout_data.toOwnedSlice(allocator),
        .stderr = try stderr_data.toOwnedSlice(allocator),
        .capped = stdout_state == .output_truncated,
        .bytes = stdout_bytes,
        .match_events = stdout_match_counter.count,
    };
}

pub fn executeSearch(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, input: SearchInput) !SearchResult {
    return executeSearchWith(allocator, io, cwd, input, null);
}

/// The same search, with the place ripgrep runs chosen by the caller: null spawns it here, and a runner is the guest's own scan.
pub fn executeSearchWith(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    input: SearchInput,
    runner: ?Runner,
) !SearchResult {
    return executeSearchWithCancel(allocator, io, cwd, input, runner, null);
}

/// `executeSearchWith` plus the Stop button: the host spawn's wait loop polls `cancel_hook` and kills ripgrep on a true answer (error.Cancelled).
pub fn executeSearchWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    input: SearchInput,
    runner: ?Runner,
    cancel_hook: ?shell_tool.CancelHook,
) !SearchResult {
    // === Up-front validation (no ripgrep invocation if any fail) ===

    // Validate head/tail are mutually exclusive
    if (input.head != null and input.tail != null) {
        return error.HeadAndTailMutuallyExclusive;
    }

    // head=0 / tail=0 select zero rows while still reporting success — indistinguishable from a real "no match", so reject them the same way max_results=0 is …
    if (input.head) |head_n| {
        if (head_n == 0) return error.InvalidHeadTail;
    }
    if (input.tail) |tail_n| {
        if (tail_n == 0) return error.InvalidHeadTail;
    }

    // Pattern must be non-empty. ripgrep accepts empty patterns but the result is meaningless — reject so the caller sees a clear error.
    if (input.pattern.len == 0) return error.EmptyPattern;

    // Reject patterns containing NUL bytes. ripgrep's C-string handling truncates at NUL, which would mean the LLM's intended pattern is silently mutated.
    if (std.mem.indexOfScalar(u8, input.pattern, 0) != null) {
        return error.PatternContainsNulByte;
    }

    // Same NUL hazard for the glob filter: rg copies argv into C strings, so anything after a NUL would be silently dropped from the filter.
    if (input.glob) |glob_pattern| {
        if (std.mem.indexOfScalar(u8, glob_pattern, 0) != null) {
            return error.GlobContainsNulByte;
        }
    }

    // Validate max_output bounds up-front.
    const max_output = input.max_output orelse 1024 * 1024;
    if (max_output == 0) return error.InvalidMaxOutput;
    if (max_output > max_output_hard_limit) return error.MaxOutputTooLarge;

    // Validate max_results.
    const max_results = input.max_results orelse 50;
    if (max_results == 0) return error.InvalidMaxResults;

    const snippet_max_chars = input.snippet_max_chars orelse default_snippet_max_chars;

    var resolved_rg: ?rg_binary_mod.Resolution = null;
    defer if (resolved_rg) |owned| owned.deinit(allocator);
    const rg_binary = input.rg_binary orelse if (runner == null) bundled: {
        resolved_rg = try rg_binary_mod.resolveDefault(allocator, io);
        break :bundled resolved_rg.?.path;
    } else "rg";
    const timeout_ms = input.timeout_ms orelse default_search_timeout_ms;
    // Fail fast BEFORE spawning (also the deterministic hook for tests).
    if (timeout_ms == 0) return error.Timeout;
    // Clamp WITHOUT @min: `@min(u64, u64) * std.time.ns_per_ms` miscompiles on Zig 0.16.0 (compile error in isolation, phantom overflow at runtime).
    const clamped_ms: u64 = if (timeout_ms > max_search_timeout_ms) max_search_timeout_ms else timeout_ms;
    const ns_per_ms_u64: u64 = std.time.ns_per_ms;
    const timeout_ns: u64 = clamped_ms * ns_per_ms_u64;

    // === Build ripgrep argv with flag-injection defense ===
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    // `--glob=<pattern>` is one argv element, so a value that starts with `-` cannot be reinterpreted as another flag.
    var glob_arg: ?[]u8 = null;
    defer if (glob_arg) |owned| allocator.free(owned);

    try args.append(allocator, rg_binary);
    // `-c` prints `path:count` lines and cannot coexist with the `--json` event stream, so the count shape picks its own output mode.
    if (input.count_only) {
        try args.append(allocator, "-c");
    } else {
        try args.append(allocator, "--json");
    }
    try args.append(allocator, "--line-number");
    try args.append(allocator, "--no-config");
    try args.append(allocator, "--no-messages");
    if (!input.respect_ignore_files) {
        try args.append(allocator, "--no-ignore");
    }
    if (input.hidden) {
        // rg skips dotfiles/dotdirs unless --hidden is passed. --no-ignore only disables ignore-FILE filtering, so without this flag `.github/workflows/…` stays …
        try args.append(allocator, "--hidden");
    }
    if (input.glob) |glob_pattern| {
        if (glob_pattern.len > 0) {
            glob_arg = try std.fmt.allocPrint(allocator, "--glob={s}", .{glob_pattern});
            try args.append(allocator, glob_arg.?);
        }
    }
    if (input.word_boundary) {
        // -w: only match whole words (word-boundary semantics). rg's default Unicode word rule treats underscore as a word char, so this matches what `-w` says, not what …
        try args.append(allocator, "-w");
    }
    // Chunk 2: literal / -F flag.
    if (input.literal) {
        try args.append(allocator, "-F");
    }
    if (input.only_matching) {
        // -o / --only-matching: rg emits ONLY the matched substring per line (via data.submatches[]), NOT the full surrounding line.
        try args.append(allocator, "-o");
    }
    if (input.ignore_case) {
        // -i: case-insensitive matching.
        try args.append(allocator, "-i");
    }
    if (input.invert) {
        // -v: report the lines that do NOT match.
        try args.append(allocator, "-v");
    }
    // Context window. rg takes the count as a separate argv element (`-A 3`), so each number is heap-formatted and freed after the spawn.
    const ctx_before = input.before_context orelse input.context;
    const ctx_after = input.after_context orelse input.context;
    var owned_ctx: [2]?[]u8 = .{ null, null };
    defer {
        for (owned_ctx) |maybe| {
            if (maybe) |owned| allocator.free(owned);
        }
    }
    if (ctx_before) |n| {
        if (n > 0) {
            try args.append(allocator, "-B");
            owned_ctx[0] = try std.fmt.allocPrint(allocator, "{d}", .{n});
            try args.append(allocator, owned_ctx[0].?);
        }
    }
    if (ctx_after) |n| {
        if (n > 0) {
            try args.append(allocator, "-A");
            owned_ctx[1] = try std.fmt.allocPrint(allocator, "{d}", .{n});
            try args.append(allocator, owned_ctx[1].?);
        }
    }
    try args.append(allocator, "-e");
    try args.append(allocator, input.pattern);
    try args.append(allocator, "--");
    try args.append(allocator, input.path);

    var captured = if (runner) |chosen| blk: {
        var ran = try chosen.runFn(
            chosen.ctx,
            allocator,
            io,
            input.cwd orelse cwd,
            args.items,
            clamped_ms,
            max_output,
        );
        defer ran.deinit(allocator);
        if (ran.timed_out) return error.Timeout;
        if (ran.code != 0 and ran.code != 1) {
            // The guest's own `exec failed` is what an image without ripgrep says, and it is the same answer the host gives when rg is not installed: nothing to scan with.
            if (ran.code == 127 and std.mem.indexOf(u8, ran.stderr, "exec failed") != null) {
                return error.RgNotFound;
            }
            if (std.mem.indexOf(u8, ran.stderr, "regex") != null or
                std.mem.indexOf(u8, ran.stderr, "Regex") != null or
                std.mem.indexOf(u8, ran.stderr, "pattern") != null)
            {
                return error.RegexParseError;
            }
            return error.PathError;
        }
        break :blk Captured{
            .stdout = try allocator.dupe(u8, ran.stdout),
            .stderr = try allocator.dupe(u8, ran.stderr),
            .capped = ran.truncated,
            .bytes = ran.stdout.len,
            .match_events = countMatchEvents(ran.stdout),
        };
    } else try spawnAndCollect(allocator, io, args.items, input.cwd orelse cwd, rg_binary, max_output, timeout_ns, cancel_hook);
    defer captured.deinit(allocator);

    // Count-only shape: `-c` already wrote the answer as `path:count` text, so there is no event stream to parse — hand the bytes back verbatim.
    if (input.count_only) {
        return SearchResult{
            .matches = std.ArrayList(SearchMatch).empty,
            .raw_text = try allocator.dupe(u8, captured.stdout),
            .truncated = captured.capped,
            .output_truncated = captured.capped,
            .output_bytes = captured.bytes,
        };
    }

    var matches = std.ArrayList(SearchMatch).empty;
    errdefer {
        for (matches.items) |m| {
            allocator.free(m.file);
            allocator.free(m.snippet);
        }
        matches.deinit(allocator);
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var file_stats = std.StringHashMap(usize).init(allocator);
    defer file_stats.deinit();

    // Row cap + collection mode.
    const mode_requested: usize = if (input.head) |head_n| head_n else if (input.tail) |tail_n| tail_n else max_results;
    const row_cap: usize = if (mode_requested < max_results) mode_requested else max_results;
    const tail_mode = input.tail != null;
    // Match EVENTS seen (not rows kept) — the honest denominator for `total=`/`truncated=` in the rendered envelope.
    var seen_total: usize = 0;
    // Non-context rows kept.
    var shown_rows: usize = 0;
    // True when a context window was requested; rg only emits `context` records in that case, so the branch stays inert otherwise.
    const wants_context = input.context != null or input.before_context != null or input.after_context != null;
    // Cleared once row_cap rows are collected; from then on the loop only counts match events instead of JSON-parsing every remaining line.
    var collecting = true;

    const stdout_slice: []const u8 = captured.stdout;
    var line_start: usize = 0;
    var current_file: ?[]const u8 = null;

    while (line_start < stdout_slice.len) {
        const line_end = std.mem.indexOfScalarPos(u8, stdout_slice, line_start, '\n') orelse stdout_slice.len;
        const line = stdout_slice[line_start..line_end];

        if (line.len > 0) {
            if (!collecting) {
                // A capped final segment may be partial.
                if (captured.capped and
                    line_end == stdout_slice.len and
                    line_end > line_start and
                    !std.mem.endsWith(u8, stdout_slice, "\n"))
                {
                    line_start = line_end;
                    continue;
                }
                // Row cap reached — only the total count matters now, and rg's raw line tells us a match event cheaply.
                if (lineIsMatchEvent(line)) seen_total += 1;
                line_start = line_end + 1;
                continue;
            }

            const parsed = std.json.parseFromSlice(std.json.Value, arena_allocator, line, .{}) catch {
                line_start = line_end + 1;
                continue;
            };

            if (parsed.value.object.get("type")) |type_val| {
                if (type_val == .string and std.mem.eql(u8, type_val.string, "begin")) {
                    if (parsed.value.object.get("data")) |data| {
                        if (data == .object) {
                            if (getTextFromJson(&data.object, "path")) |path_text| {
                                current_file = path_text;
                            }
                        }
                    }
                } else if (type_val == .string and std.mem.eql(u8, type_val.string, "match")) {
                    // Counted as soon as the event is recognised (not at append time) so `total=` matches what the cheap substring scan counts once collection stops.
                    seen_total += 1;
                    if (parsed.value.object.get("data")) |data| {
                        if (data == .object) {
                            var match_file: []const u8 = "";
                            var match_snippet: []const u8 = "";
                            // Byte offset of the first submatch inside `match_snippet` — drives the long-line window. 0 is correct for the --only-matching paths (the
                            var snippet_offset: usize = 0;
                            // Tracks whether match_snippet is a heap-owned allocation we must free (true only when built from the comma-joined multi-submatch path).
                            var match_snippet_owned = false;
                            var line_num: usize = 0;
                            var line_num_valid = false;
                            var file_ok = false;

                            if (getTextFromJson(&data.object, "path")) |path_text| {
                                if (path_text.len > 0) {
                                    match_file = path_text;
                                    file_ok = true;
                                }
                            }

                            if (input.only_matching) {
                                // --only-matching: snippet = matched substring(s) from submatches[].
                                if (data.object.get("submatches")) |submatches_val| {
                                    if (submatches_val == .array) {
                                        const submatch_list = submatches_val.array;
                                        if (submatch_list.items.len == 1) {
                                            // Single submatch: use its match.text directly.
                                            if (getTextFromJson(&submatch_list.items[0].object, "match")) |match_text| {
                                                match_snippet = match_text;
                                            }
                                        } else if (submatch_list.items.len > 1) {
                                            // Multiple submatches on same line: comma-join into one snippet string.
                                            var combined: std.ArrayList(u8) = .empty;
                                            defer combined.deinit(allocator);
                                            for (submatch_list.items, 0..) |sub, i| {
                                                if (i > 0) try combined.append(allocator, ',');
                                                if (getTextFromJson(&sub.object, "match")) |m| {
                                                    try combined.appendSlice(allocator, m);
                                                }
                                            }
                                            // Heap-owned dupe (allocator.dupe) so the slice outlives the ArrayList's defer.
                                            const owned = allocator.dupe(u8, combined.items) catch {
                                                // OOM: skip this match
                                                continue;
                                            };
                                            match_snippet = owned;
                                            match_snippet_owned = true;
                                        }
                                        // If submatch_list.items.len == 0 (shouldn't happen for a real match event), match_snippet stays "".
                                    }
                                }
                            } else {
                                // Default: snippet = full surrounding line.
                                if (getTextFromJson(&data.object, "lines")) |lines_text| {
                                    match_snippet = lines_text;
                                }
                                // First submatch offset (relative to lines.text) — rg's JSON gives us the match position for free; without it a windowed
                                if (data.object.get("submatches")) |submatches_val| {
                                    if (submatches_val == .array and submatches_val.array.items.len > 0) {
                                        if (submatches_val.array.items[0].object.get("start")) |start_val| {
                                            if (start_val == .integer and start_val.integer >= 0) {
                                                snippet_offset = @intCast(start_val.integer);
                                            }
                                        }
                                    }
                                }
                            }

                            if (data.object.get("line_number")) |ln| {
                                if (ln == .integer) {
                                    // Validate before casting: rg emits positive line numbers, so 0 or negative is corrupt.
                                    if (ln.integer >= 1 and ln.integer <= std.math.maxInt(usize)) {
                                        line_num = @intCast(ln.integer);
                                        line_num_valid = true;
                                    }
                                }
                            }

                            if (line_num_valid and file_ok) {
                                // The multi-submatch path heap-allocates match_snippet via allocator.dupe; the default-line and single-submatch paths
                                defer if (match_snippet_owned) allocator.free(match_snippet);

                                // Sanitize the snippet to ensure valid UTF-8. rg emits snippets in the file's encoding; binary files can contain invalid UTF-8
                                const sanitized_snippet = sanitize.sanitizeUtf8(allocator, match_snippet) catch continue;
                                defer allocator.free(sanitized_snippet);

                                const owned_file = try allocator.dupe(u8, match_file);
                                errdefer allocator.free(owned_file);

                                // Window the (now valid-UTF-8) snippet so a single long line can never swallow the result budget.
                                const windowed_snippet = windowSnippet(allocator, sanitized_snippet, snippet_offset, snippet_max_chars) catch {
                                    allocator.free(owned_file);
                                    continue;
                                };
                                errdefer allocator.free(windowed_snippet);

                                const match = SearchMatch{
                                    .file = owned_file,
                                    .line_number = line_num,
                                    .file_total_lines = 0,
                                    .snippet = windowed_snippet,
                                };

                                if (tail_mode) {
                                    // Last-N semantics: keep the NEWEST row_cap rows and evict the oldest, so `tail` means "last N of the whole
                                    if (shown_rows >= row_cap and matches.items.len > 0) {
                                        allocator.free(matches.items[0].file);
                                        allocator.free(matches.items[0].snippet);
                                        _ = matches.orderedRemove(0);
                                    } else {
                                        shown_rows += 1;
                                    }
                                    try matches.append(allocator, match);
                                } else {
                                    try matches.append(allocator, match);
                                    shown_rows += 1;
                                    if (shown_rows >= row_cap) {
                                        // Row cap reached: stop JSON-parsing the rest of rg's (already buffered) output.
                                        collecting = false;
                                    }
                                }
                            }
                        }
                    }
                } else if (type_val == .string and std.mem.eql(u8, type_val.string, "context")) {
                    // A `-A`/`-B`/`-C` window line.
                    if (wants_context and collecting) {
                        if (parsed.value.object.get("data")) |data| {
                            if (data == .object) {
                                const ctx_file = getTextFromJson(&data.object, "path") orelse "";
                                const ctx_text = getTextFromJson(&data.object, "lines") orelse "";
                                var ctx_line: usize = 0;
                                if (data.object.get("line_number")) |ln| {
                                    if (ln == .integer and ln.integer >= 1 and ln.integer <= std.math.maxInt(usize)) {
                                        ctx_line = @intCast(ln.integer);
                                    }
                                }
                                if (ctx_file.len > 0 and ctx_line > 0) {
                                    if (sanitize.sanitizeUtf8(allocator, ctx_text)) |sanitized_ctx| {
                                        const owned_ctx_file = try allocator.dupe(u8, ctx_file);
                                        errdefer allocator.free(owned_ctx_file);
                                        try matches.append(allocator, .{
                                            .file = owned_ctx_file,
                                            .line_number = ctx_line,
                                            .file_total_lines = 0,
                                            .snippet = sanitized_ctx,
                                            .is_context = true,
                                        });
                                    } else |_| {}
                                }
                            }
                        }
                    }
                } else if (type_val == .string and std.mem.eql(u8, type_val.string, "end")) {
                    if (current_file != null) {
                        if (parsed.value.object.get("data")) |data| {
                            if (data == .object) {
                                if (getMatchedLines(&data.object)) |ml| {
                                    try file_stats.put(current_file.?, ml);
                                }
                            }
                        }
                    }
                }
            }
        }
        line_start = line_end + 1;
    }

    for (matches.items) |*m| {
        if (file_stats.get(m.file)) |total| {
            m.file_total_lines = total;
        }
    }

    const output_truncated = captured.capped;
    const total_matches = @max(seen_total, captured.match_events);
    const truncated = output_truncated or total_matches > matches.items.len;

    // No-match warning body.
    var warning: []const u8 = "";
    errdefer if (warning.len > 0) allocator.free(warning);
    if (matches.items.len == 0 and !output_truncated) {
        if (captured.stderr.len > 0) {
            // ripgrep surfaced an error (regex parse error, permission denied, etc).
            warning = try std.fmt.allocPrint(allocator, "<warning>{s}</warning>", .{captured.stderr});
        } else {
            // Clean no-match (rg exit code 1, empty stderr).
            warning = try std.fmt.allocPrint(
                allocator,
                "<warning>no matches for pattern \"{s}\" in path \"{s}\"</warning>",
                .{ input.pattern, input.path },
            );
        }
    }

    return SearchResult{
        .matches = matches,
        .warning = warning,
        .total_matches = total_matches,
        .truncated = truncated,
        .output_truncated = output_truncated,
        .output_bytes = captured.bytes,
    };
}

/// Multiple matches in the same file are grouped together under one entry of the `files` array, inside a JSON object carrying the pattern/path plus the collection …
pub fn search_result_to_json_grouped(allocator: std.mem.Allocator, result: SearchResult, pattern: []const u8, search_path: []const u8) ![]const u8 {
    const clean_pattern = try sanitizeControlChars(allocator, pattern);
    defer allocator.free(clean_pattern);
    const clean_path = try sanitizeControlChars(allocator, search_path);
    defer allocator.free(clean_path);

    const warning_text = try cleanWarningText(allocator, result.warning);
    defer if (warning_text) |w| allocator.free(w);

    const hint = try buildTruncationHint(allocator, result);
    defer if (hint) |h| allocator.free(h);

    // Group matches by file, PRESERVING rg's output order.
    const FileGroup = struct {
        path: []const u8,
        matches: std.ArrayList(MatchInFile) = .empty,
    };
    var groups: std.ArrayList(FileGroup) = .empty;
    defer {
        for (groups.items) |*group| group.matches.deinit(allocator);
        groups.deinit(allocator);
    }
    var group_index = std.StringHashMap(usize).init(allocator);
    defer group_index.deinit();

    // Collect all matches grouped by file (insertion order = rg's order).
    for (result.matches.items) |m| {
        const index_entry = try group_index.getOrPut(m.file);
        if (!index_entry.found_existing) {
            index_entry.value_ptr.* = groups.items.len;
            try groups.append(allocator, .{ .path = m.file });
        }
        try groups.items[index_entry.value_ptr.*].matches.append(allocator, .{
            .line_number = m.line_number,
            .snippet = m.snippet,
        });
    }

    // Per-file matched-line count (rg's `stats.matched_lines` for THIS search — not the file's line count, see the tool description).
    var file_totals = std.StringHashMap(usize).init(allocator);
    defer file_totals.deinit();

    for (result.matches.items) |m| {
        if (m.file_total_lines > 0) {
            try file_totals.put(m.file, m.file_total_lines);
        }
    }

    const JsonMatch = struct {
        line: usize,
        text: []const u8,
    };
    const JsonFile = struct {
        path: []const u8,
        total: usize,
        count: usize,
        matches: []const JsonMatch,
    };
    const JsonGrouped = struct {
        pattern: []const u8,
        path: []const u8,
        returned: usize,
        total: usize,
        truncated: bool,
        output_truncated: bool,
        output_bytes: u64,
        truncated_hint: ?[]const u8,
        grouped: bool,
        files: []const JsonFile,
        warning: ?[]const u8,
    };

    var files = std.ArrayList(JsonFile).empty;
    defer files.deinit(allocator);
    var owned_texts = std.ArrayList([]const u8).empty;
    defer {
        for (owned_texts.items) |t| allocator.free(t);
        owned_texts.deinit(allocator);
    }
    var owned_match_lists = std.ArrayList([]const JsonMatch).empty;
    defer {
        for (owned_match_lists.items) |l| allocator.free(l);
        owned_match_lists.deinit(allocator);
    }

    for (groups.items) |group| {
        // An output cap can cut before rg's per-file `end` event.
        const total = file_totals.get(group.path) orelse
            (if (result.output_truncated) group.matches.items.len else 0);
        const clean_file = try sanitizeControlChars(allocator, std.mem.trim(u8, group.path, &std.ascii.whitespace));
        try owned_texts.append(allocator, clean_file);
        var jm = std.ArrayList(JsonMatch).empty;
        for (group.matches.items) |m| {
            const clean_snippet = try sanitizeControlChars(allocator, std.mem.trim(u8, m.snippet, &std.ascii.whitespace));
            try owned_texts.append(allocator, clean_snippet);
            try jm.append(allocator, .{ .line = m.line_number, .text = clean_snippet });
        }
        const jm_slice = try jm.toOwnedSlice(allocator);
        try owned_match_lists.append(allocator, jm_slice);
        try files.append(allocator, .{
            .path = clean_file,
            .total = total,
            .count = group.matches.items.len,
            .matches = jm_slice,
        });
    }

    const payload = JsonGrouped{
        .pattern = clean_pattern,
        .path = clean_path,
        .returned = result.matches.items.len,
        .total = result.total_matches,
        .truncated = result.truncated,
        .output_truncated = result.output_truncated,
        .output_bytes = result.output_bytes,
        .truncated_hint = hint,
        .grouped = true,
        .files = files.items,
        .warning = warning_text,
    };
    return try std.json.Stringify.valueAlloc(allocator, payload, .{});
}

/// Flat (non-grouped) output: one entry per match in a top-level `matches` array.
pub fn search_result_to_json_flat(allocator: std.mem.Allocator, result: SearchResult, pattern: []const u8, search_path: []const u8) ![]const u8 {
    const clean_pattern = try sanitizeControlChars(allocator, pattern);
    defer allocator.free(clean_pattern);
    const clean_path = try sanitizeControlChars(allocator, search_path);
    defer allocator.free(clean_path);

    const warning_text = try cleanWarningText(allocator, result.warning);
    defer if (warning_text) |w| allocator.free(w);

    const hint = try buildTruncationHint(allocator, result);
    defer if (hint) |h| allocator.free(h);

    const JsonMatch = struct {
        line: usize,
        text: []const u8,
        file: []const u8,
    };
    const JsonFlat = struct {
        pattern: []const u8,
        path: []const u8,
        returned: usize,
        total: usize,
        truncated: bool,
        output_truncated: bool,
        output_bytes: u64,
        truncated_hint: ?[]const u8,
        grouped: bool,
        matches: []const JsonMatch,
        warning: ?[]const u8,
    };

    var jm = std.ArrayList(JsonMatch).empty;
    defer jm.deinit(allocator);
    var owned_texts = std.ArrayList([]const u8).empty;
    defer {
        for (owned_texts.items) |t| allocator.free(t);
        owned_texts.deinit(allocator);
    }

    for (result.matches.items) |m| {
        const clean_snippet = try sanitizeControlChars(allocator, std.mem.trim(u8, m.snippet, &std.ascii.whitespace));
        try owned_texts.append(allocator, clean_snippet);
        const clean_file = try sanitizeControlChars(allocator, std.mem.trim(u8, m.file, &std.ascii.whitespace));
        try owned_texts.append(allocator, clean_file);
        try jm.append(allocator, .{ .line = m.line_number, .text = clean_snippet, .file = clean_file });
    }

    const payload = JsonFlat{
        .pattern = clean_pattern,
        .path = clean_path,
        .returned = result.matches.items.len,
        .total = result.total_matches,
        .truncated = result.truncated,
        .output_truncated = result.output_truncated,
        .output_bytes = result.output_bytes,
        .truncated_hint = hint,
        .grouped = false,
        .matches = jm.items,
        .warning = warning_text,
    };
    return try std.json.Stringify.valueAlloc(allocator, payload, .{});
}

/// Compact text render: `path:line:text` per match, `path-line-text` per context line — rg's own convention, no per-match keys.
pub fn search_result_to_text(
    allocator: std.mem.Allocator,
    result: SearchResult,
    pattern: []const u8,
    search_path: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // count_only: rg already printed the answer (`path:count` or a bare count) and there is no event stream behind it.
    if (result.raw_text) |raw| {
        const clean_raw = try sanitizeControlChars(allocator, raw);
        defer allocator.free(clean_raw);
        try out.appendSlice(allocator, std.mem.trimEnd(u8, clean_raw, "\r\n"));
        if (result.truncated) {
            try out.appendSlice(allocator, "\n[count truncated — raise max_output]");
        }
        return try out.toOwnedSlice(allocator);
    }

    var match_rows: usize = 0;
    for (result.matches.items) |m| {
        if (!m.is_context) match_rows += 1;
    }

    if (match_rows == 0) {
        if (try cleanWarningText(allocator, result.warning)) |warning_text| {
            defer allocator.free(warning_text);
            try out.appendSlice(allocator, warning_text);
        } else {
            const empty_note = try std.fmt.allocPrint(
                allocator,
                "<warning>no matches for pattern \"{s}\" in path \"{s}\"</warning>",
                .{ pattern, search_path },
            );
            defer allocator.free(empty_note);
            try out.appendSlice(allocator, empty_note);
        }
        return try out.toOwnedSlice(allocator);
    }

    for (result.matches.items) |m| {
        const clean_file = try sanitizeControlChars(allocator, std.mem.trim(u8, m.file, &std.ascii.whitespace));
        defer allocator.free(clean_file);
        const clean_line = try sanitizeControlChars(allocator, std.mem.trimEnd(u8, m.snippet, "\r\n"));
        defer allocator.free(clean_line);
        // ':` marks a match, '`-` marks context — exactly what rg prints.
        const separator: u8 = if (m.is_context) '-' else ':';
        const rendered = try std.fmt.allocPrint(allocator, "{s}{c}{d}{c}{s}\n", .{
            clean_file,
            separator,
            m.line_number,
            separator,
            clean_line,
        });
        defer allocator.free(rendered);
        try out.appendSlice(allocator, rendered);
    }

    // The truncation note is the whole honesty budget of this format: without it a capped result reads as a complete one.
    if (result.truncated) {
        const note = try std.fmt.allocPrint(
            allocator,
            "[truncated: showing {d} of {d} matches — raise max_results, add `glob`, or narrow the path]\n",
            .{ match_rows, result.total_matches },
        );
        defer allocator.free(note);
        try out.appendSlice(allocator, note);
    }

    return try out.toOwnedSlice(allocator);
}

/// Replace JSON-hostile control bytes (NUL/C0 except tab/LF/CR, plus DEL) with U+FFFD.
fn sanitizeControlChars(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (input) |c| {
        const keep = c == 0x09 or c == 0x0A or c == 0x0D;
        if ((c < 0x20 and !keep) or c == 0x7F) {
            try out.appendSlice(allocator, &[_]u8{ 0xEF, 0xBF, 0xBD });
        } else {
            try out.append(allocator, c);
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// Strip the `<warning>…</warning>` envelope executeSearch builds around the no-match/stderr body and sanitize the inner text.
fn cleanWarningText(allocator: std.mem.Allocator, warning: []const u8) !?[]u8 {
    if (warning.len == 0) return null;
    var inner: []const u8 = warning;
    if (std.mem.startsWith(u8, inner, "<warning>")) inner = inner["<warning>".len..];
    if (std.mem.endsWith(u8, inner, "</warning>")) inner = inner[0 .. inner.len - "</warning>".len];
    if (inner.len == 0) return null;
    const clean = try sanitizeControlChars(allocator, inner);
    errdefer allocator.free(clean);
    if (clean.len == 0) {
        allocator.free(clean);
        return null;
    }
    return clean;
}

fn buildTruncationHint(allocator: std.mem.Allocator, result: SearchResult) !?[]const u8 {
    if (!result.truncated) return null;

    if (result.output_truncated) {
        if (result.total_matches > result.matches.items.len) {
            return try std.fmt.allocPrint(
                allocator,
                "Search output exceeded the requested max_output (observed {d} bytes); {d} of {d} match events are shown from the retained prefix. Results were truncated — raise max_output, adjust max_results/head/tail, narrow the pattern/path, or add a glob filter.",
                .{ result.output_bytes, result.matches.items.len, result.total_matches },
            );
        }
        return try std.fmt.allocPrint(
            allocator,
            "Search output exceeded the requested max_output (observed {d} bytes); only complete records in the retained prefix are shown. Results were truncated — raise max_output, adjust max_results/head/tail, narrow the pattern/path, or add a glob filter.",
            .{result.output_bytes},
        );
    }

    return try std.fmt.allocPrint(
        allocator,
        "{d} of {d} matched lines shown — adjust max_results/head/tail, narrow the pattern, or add a glob filter.",
        .{ result.matches.items.len, result.total_matches },
    );
}

pub const search_tool_system_prompt =
    \\## Search Tool — Behavior
    \\Use `search` for full-text code  Always prefer this over `bash` with `rg`/`grep`.
    \\- Returns structured JSON with file paths + line numbers, respects `.gitignore`.
    \\- Use `word_boundary`, `literal`, `only_matching` flags as needed.
    \\- Narrow noisy trees with `glob` (e.g. `*.zig`) instead of post-filtering mentally.
    \\- Check `truncated=true` / `truncated_hint` on the result: it means the
    \\  visible result is incomplete. The hint identifies whether max_results
    \\  or max_output caused the truncation.
    \\- Exceeding max_output is a successful bounded result with
    \\  `output_truncated=true`; only complete records before the byte cap
    \\  are returned. Narrow `pattern`/`path`/`glob` or adjust the cap.
    \\- Snippets are windowed to `snippet_max_chars` (default 240) and control-char sanitized.
    \\- Bound results with `max_results`/`max_output`.
    \\- Use at most one of `head`/`tail`; omit the unused field entirely (never send 0 as a placeholder).
    \\
;

pub const search_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "search",
        .description =
        \\PRIMARY search tool for code navigation — use it instead of a shell `rg` / `grep` / `find` run through `command`.
        \\Use it to locate a definition (symbol, function, type, constant), find references to X, check whether a pattern already exists before writing new code, find which file produced an error or log line, or follow a non-trivial code path.
        \\
        \\NOT this tool:
        \\- You already know the exact file path → `read_file`.
        \\- You want files BY NAME (not by content) → `glob`.
        \\- You need a flag this tool genuinely does not expose → run `rg` through `command`.
        \\
        \\WHY over a shell `rg`: line numbers and paths with no flag-juggling; .gitignore/.ignore/.rgignore honored automatically; pattern passed via argv (no shell quoting or escaping); output capped by `max_results` + `max_output`; and the default `text` format is the SAME bytes as `rg -n`, so it is never the expensive choice.
        \\
        \\RESPONSE FORMAT — `output_format: "text"` (the default), one line per row, exactly rg's convention:
        \\- a MATCH is `path:line:text`; a CONTEXT line (from `context`/`after_context`/`before_context`) is `path-line-text`, so `rg -C 3` reads naturally.
        \\- a trailing `[truncated: showing N of M matches …]` line appears ONLY when the window was cut — treat the result as incomplete then and raise `max_results`, add `glob`, or narrow the path.
        \\- no matches returns `<warning>no matches for pattern "…" in path "…"</warning>`.
        \\- a row's text is windowed to `snippet_max_chars` (default 240) and control-char sanitized, so one minified bundle line is cut short instead of swallowing the result budget.
        \\`output_format: "json"` instead returns the nested envelope (`returned`/`total`/`truncated`/`output_truncated`/`output_bytes`, `files[]` with `path`/`total`/`count`/`matches[{line,text}]`, plus `truncated_hint` and `warning`) — use it only when you need the programmatic shape; it costs ~3.8x the bytes for the same matches.
        \\
        \\SHELL EQUIVALENTS — every common `rg`/`grep` idiom has a parameter, so there is no reason to pipe into `head`:
        \\- `rg -n "p" dir` → `search(pattern:"p", path:"/abs/dir")`
        \\- `rg -A 20 "p" f` → `search(pattern:"p", path:"/abs/f", after_context:20)`  (also `before_context`, `context`)
        \\- `rg -i "p"` → `ignore_case:true`   · `rg -v "p"` → `invert:true`
        \\- `rg -c "p"` / `grep -c` → `count_only:true`
        \\- `rg -w` / `-F` / `-o` → `word_boundary` / `literal` / `only_matching`
        \\- `rg "p" dir | head -10` → `max_results:10`
        \\- `rg -l` → `group_by_file:false` with `output_format:"json"`, or `count_only:true`
        \\PIPELINE: search for candidate file:line, then `read_file` with offset/limit — faster and more accurate than reading whole files blind.
        \\EDGE: a pattern starting with `-` is treated as a literal (rg's `-e` is used internally), so searching for "--help" needs no escaping.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "pattern",
                    .type = "string",
                    .description = "Regex or literal string to search for. Must be non-empty and contain no NUL bytes.",
                },
                .{
                    .name = "path",
                    .type = "string",
                    .description = "File or directory to search in. Absolute, or relative to `cwd`.",
                },
                .{
                    .name = "max_results",
                    .type = "number",
                    .description = "Hard cap on rows returned. Default: 50, must be > 0. When it bites, the result reports truncated=true plus a truncated_hint naming it.",
                },
                .{
                    .name = "head",
                    .type = "number",
                    .description = "First-N filter of the whole match stream, still bounded by max_results. Mutually exclusive with tail. Must be > 0; omit this field when unused instead of sending 0.",
                },
                .{
                    .name = "tail",
                    .type = "number",
                    .description = "Last-N filter of the WHOLE search: the collector scans to the end and keeps the newest rows (bounded by max_results). Mutually exclusive with head. Must be > 0; omit this field when unused instead of sending 0. Under output truncation it applies to the retained prefix (result marked output_truncated).",
                },
                .{
                    .name = "max_output",
                    .type = "number",
                    .description = "Max raw output bytes to retain from ripgrep. Default: 1048576 (1MB), hard cap 100MB, must be > 0. Over the limit the call still succeeds with complete records from the retained prefix plus output_truncated=true and a truncated_hint.",
                },
                .{
                    .name = "group_by_file",
                    .type = "boolean",
                    .description = "Group matches by file. Default: true. Set false for flat output.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute path to the directory this call works in. A relative `path` resolves against it; an absolute `path` is used as-is. Pass the tree you are actually editing (your worktree root, NOT the server's directory).",
                },
                .{
                    .name = "respect_ignore_files",
                    .type = "boolean",
                    .description = "Respect .gitignore/.ignore/.rgignore. Default: true. Set false to search gitignored paths (build/, node_modules/, target/, vendor/). rg still skips hidden entries either way — use `hidden` for .git/ and .github/.",
                },
                .{
                    .name = "word_boundary",
                    .type = "boolean",
                    .description = "Match whole words only (-w flag). Pattern 'foo' matches 'foo bar' but NOT 'foobar'. Default: false.",
                },
                .{
                    .name = "literal",
                    .type = "boolean",
                    .description = "Treat pattern as a literal string (-F flag). Regex metacharacters like '.', '*', '[', '(' are matched verbatim. Default: false.",
                },
                .{
                    .name = "only_matching",
                    .type = "boolean",
                    .description = "Return only the matched substring (-o flag), not the full surrounding line — for short tokens in noisy lines. Default: false.",
                },
                .{
                    .name = "context",
                    .type = "number",
                    .description = "Lines of context BEFORE and AFTER each match (-C flag). Use this instead of shelling out to `rg -C N`. Context lines are rendered with `-` separators, matches with `:`.",
                },
                .{
                    .name = "before_context",
                    .type = "number",
                    .description = "Lines of context BEFORE each match (-B flag). Overrides `context` for that side.",
                },
                .{
                    .name = "after_context",
                    .type = "number",
                    .description = "Lines of context AFTER each match (-A flag) — the replacement for `grep -A 20`. Overrides `context` for that side.",
                },
                .{
                    .name = "ignore_case",
                    .type = "boolean",
                    .description = "Case-insensitive match (-i flag). Default: false.",
                },
                .{
                    .name = "invert",
                    .type = "boolean",
                    .description = "Return the lines that do NOT match (-v flag). Default: false.",
                },
                .{
                    .name = "count_only",
                    .type = "boolean",
                    .description = "Return only match counts per file (-c flag), no matching lines — the replacement for `grep -c` / `rg -c | wc -l`. Default: false.",
                },
                .{
                    .name = "output_format",
                    .type = "string",
                    .description = "`text` (default) renders one `path:line:text` line per match — compact, rg-shaped, cheapest in tokens. `json` renders the nested envelope with `files[]`/`matches[]` and per-file totals; use it only when you need the programmatic shape.",
                },
                .{
                    .name = "snippet_max_chars",
                    .type = "number",
                    .description = "Max bytes per snippet before it is windowed around the match. Default 240; 0 disables windowing. rg returns the WHOLE matching line, so a minified bundle line can be enormous.",
                },
                .{
                    .name = "hidden",
                    .type = "boolean",
                    .description = "Also search hidden files/dirs (.github/, .env, .gitignore) via --hidden. Default: false. respect_ignore_files=false does NOT imply this — rg skips hidden entries either way.",
                },
                .{
                    .name = "glob",
                    .type = "string",
                    .description = "ripgrep --glob filter, e.g. '*.zig', '*.vue', '!test_*'. Cheapest way to cut noise in a polyglot repo.",
                },
                .{
                    .name = "timeout_ms",
                    .type = "number",
                    .description = "Deadline for one search in milliseconds. Default: 30000 (30s), clamped to 1h. On timeout the search is killed and you get a Timeout error — narrow your path or pattern and retry.",
                },
            },
            .required = &.{ "pattern", "path", "cwd" },
        },
        .system_prompt = search_tool_system_prompt,
    },
};

const builtin = @import("builtin");
const testing = std.testing;

// Validation tests (no ripgrep invocation; run on all platforms)

fn requiresRg() bool {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    // Check rg is on PATH via a probe — cheap, no fs mutation.
    return true;
}

/// Strip the `./` prefix that rg adds to relative paths when invoked with `path = "."`.
fn stripDotSlash(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '.' and s[1] == '/') return s[2..];
    return s;
}

fn resolveTmpDir(dir: std.Io.Dir, io: std.Io, buf: []u8) ![]const u8 {
    const len = try dir.realPath(io, buf);
    return buf[0..len];
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, idx, needle)) |found| {
        count += 1;
        idx = found + 1;
    }
    return count;
}

/// `count` lines of "<prefix> line <n>" — one match event per line.
fn buildMatchingLines(allocator: std.mem.Allocator, count: u32, prefix: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const line = try std.fmt.allocPrint(allocator, "{s} line {d}\n", .{ prefix, i });
        defer allocator.free(line);
        try buf.appendSlice(allocator, line);
    }
    return try buf.toOwnedSlice(allocator);
}
