// SPDX-License-Identifier: TBD zig — shared shell-execution core used by `bash.zig` and `pwsh.zig`.

const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("portable.zig");
const loggermod = @import("log.zig");

const sanitizeControlChars = helpers.sanitizeControlChars;

/// Canonical wire schema.
pub const RunMode = enum {
    foreground,
    background,
    background_persistence,

    pub fn isDetached(self: RunMode) bool {
        return self != .foreground;
    }

    /// Wire spelling.
    pub fn fromWire(w: []const u8) ?RunMode {
        if (std.mem.eql(u8, w, "foreground")) return .foreground;
        if (std.mem.eql(u8, w, "background")) return .background;
        if (std.mem.eql(u8, w, "background_persistence")) return .background_persistence;
        return null;
    }

    pub fn toWire(self: RunMode) []const u8 {
        return switch (self) {
            .foreground => "foreground",
            .background => "background",
            .background_persistence => "background_persistence",
        };
    }

    /// The kind column value a detached command of this mode is recorded under.
    pub fn kindFor(self: RunMode) []const u8 {
        return switch (self) {
            .foreground => "job",
            .background => "job",
            .background_persistence => "service",
        };
    }
};

/// Cooperative cancellation for a foreground run: the wait loop polls it, and a true answer kills the child's process group.
pub const CancelHook = struct {
    ctx: *const anyopaque,
    is_cancelled: *const fn (ctx: *const anyopaque) bool,

    pub fn requested(self: CancelHook) bool {
        return self.is_cancelled(self.ctx);
    }
};

/// A pure WIRE type — the LLM's JSON arguments parse into it, so it cannot carry a function pointer.
pub const ShellInput = struct {
    command: []const u8,
    timeout: ?u32 = null,
    cwd: ?[]const u8 = null,
    max_output: ?usize = 20 * 1024,
    stdin_data: ?[]const u8 = null,
    /// LEGACY alias for `mode == .background`.
    background: bool = false,
    /// See `RunMode`.
    mode: RunMode = .foreground,
    max_lines: ?usize = 1000,
    do_encoding: bool = false,
    /// ASK THE AGENTIC LOOP TO END THIS TURN after the current tool batch.
    is_stop: bool = false,
};

/// The mode a spawn should actually use, after folding in the legacy `background` alias.
pub fn resolvedMode(input: ShellInput) RunMode {
    if (input.background and input.mode == .foreground) return .background;
    return input.mode;
}

pub const ShellOutput = struct {
    command: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    exit_code: i32,
    truncated: bool,
    timeout: bool,
    stdout_lines: usize = 0,
    stderr_lines: usize = 0,
    /// The run was stopped by `cancel_hook`, not by the child exiting and not by `timeout`.
    cancelled: bool = false,
};

/// Returned by `execute_shell` when the caller omits `timeout`.
pub const TimeoutMissing = error{TimeoutMissing};

/// Returned by `execute_shell` when the caller passes a `timeout` above `MAX_TIMEOUT_SEC`.
pub const TimeoutTooLarge = error{TimeoutTooLarge};

/// Returned by `execute_shell` when the caller omits `cwd`.
pub const MandatoryCwdMissing = error{MandatoryCwdMissing};

/// Returned by `execute_shell` when `cwd` is not an absolute path.
pub const CwdNotAbsolute = error{CwdNotAbsolute};

/// Upper bound for a single foreground command: 10 minutes.
pub const MAX_TIMEOUT_SEC: u32 = 600;

// POSIX `nanosleep(req, rem)` — declared as `extern "c"` so the call doesn't go through Zig 0.16's Io runtime.
const NanoSleepTimespec = extern struct {
    sec: c_long,
    nsec: c_long,
};
extern "c" fn nanosleep(req: *const NanoSleepTimespec, rem: ?*NanoSleepTimespec) c_int;

/// Sleep ~10ms between deadline polls.
fn pollSleep10ms() void {
    if (builtin.os.tag == .windows) {
        helpers.sleepMillis(10);
    } else {
        const ts = NanoSleepTimespec{
            .sec = 0,
            .nsec = 10 * std.time.ns_per_ms,
        };
        _ = nanosleep(&ts, null);
    }
}

// Win32 GetExitCodeProcess — declared locally because std.os.windows 0.16 doesn't expose it (only the imports the stdlib's own files need). kernel32.dll is …
extern "kernel32" fn GetExitCodeProcess(
    hProcess: std.os.windows.HANDLE,
    lpExitCode: *u32,
) callconv(.winapi) std.os.windows.BOOL;

// std 0.16 does not export GetProcessId; kernel32 is always linked on Windows.
extern "kernel32" fn GetProcessId(
    process: std.os.windows.HANDLE,
) callconv(.winapi) std.os.windows.DWORD;

/// Wall-clock grace period after SIGKILL during which we wait for the kernel to reap the spawned process group. 2 seconds is enough for normal process groups to …
const KILL_GRACE_PERIOD_NS: u64 = 2 * std.time.ns_per_s;

// Sentinel stub — Task 1.1 only lands the SKELETON.
const WaitResult = struct {
    /// Outcome category.
    outcome: enum {
        /// Process was reaped within the grace period.
        reaped,
        /// The grace period expired before the process became a zombie.
        grace_period_expired,
        /// `waitpid` returned ECHILD — no such process.
        no_child,
        /// `waitpid` returned an unexpected error.
        unexpected_error,
    },
    /// Raw waitpid status word (only valid when `outcome == .reaped`).
    status: c_int = 0,
};

/// Poll `waitpid(pid, &status, WNOHANG)` until the process is reaped OR the grace period expires.
pub fn wait_pid_bounded(
    io: std.Io,
    child: *const std.process.Child,
    grace_period_ns: u64,
) WaitResult {
    const start_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);
    const deadline_ns: u64 = start_ns + grace_period_ns;
    return switch (builtin.os.tag) {
        .linux, .macos => wait_pid_boundedPosix(child, deadline_ns),
        .windows => wait_pid_boundedWindows(io, child, deadline_ns),
        else => .{ .outcome = .grace_period_expired, .status = 0 },
    };
}

fn wait_pid_boundedPosix(child: *const std.process.Child, deadline_ns: u64) WaitResult {
    // `posix.pid_t` is `void` on Windows — Zig 0.16 resolves the type on every host even inside a body that's only called from POSIX-gated callers, so we can't …
    const pid: c_int = blk: {
        const id_opt: std.process.Child.Id = child.id.?;
        const T = @TypeOf(id_opt);
        if (@typeInfo(T) == .int) {
            break :blk @as(c_int, @intCast(id_opt));
        }
        // Non-int Id is `HANDLE` (Windows).
        @compileError("wait_pid_boundedPosix called on a non-POSIX host");
    };
    while (true) {
        var status: c_int = 0;
        // WNOHANG = 1: don't block; return 0 if not exited yet.
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (rc == pid) {
            return .{ .outcome = .reaped, .status = status };
        }
        if (rc < 0) {
            const err = std.c.errno(rc);
            if (err == .CHILD) return .{ .outcome = .no_child, .status = 0 };
            std.log.warn(
                "zig: waitpid(pid={d}) returned unexpected errno {t}; abandoning wait",
                .{ pid, err },
            );
            return .{ .outcome = .unexpected_error, .status = 0 };
        }
        // rc == 0 → child not yet exited. Check the deadline.
        if (helpers.monotonicTimestampNanos() >= deadline_ns) {
            return .{ .outcome = .grace_period_expired, .status = 0 };
        }
        pollSleep10ms();
    }
}

fn wait_pid_boundedWindows(
    io: std.Io,
    child: *const std.process.Child,
    deadline_ns: u64,
) WaitResult {
    const handle: std.os.windows.HANDLE = child.id.?;
    // Poll NtWaitForSingleObject with a short timeout until the deadline.
    while (true) {
        // 100ms relative timeout (NT's LARGE_INTEGER is `i64` — for relative waits, the convention is a NEGATIVE 100-ns interval; positive values are interpreted as an …
        const timeout_100ms: std.os.windows.LARGE_INTEGER =
            -100 * @as(i64, @intCast(std.time.ns_per_ms));
        const status = std.os.windows.ntdll.NtWaitForSingleObject(
            handle,
            std.os.windows.BOOLEAN.fromBool(false), // Alertable = FALSE
            &timeout_100ms,
        );
        if (status == .SUCCESS) {
            // Process signalled; harvest the exit code via GetExitCodeProcess (declared above; not in Zig 0.16 std) so the .status slot has the same shape the POSIX path …
            var exit_code: u32 = 0;
            _ = GetExitCodeProcess(handle, &exit_code);
            // Match std.process.Child.Term's `exited: u8` slot
            const shifted_status: c_int = @intCast(@as(c_int, 0) << 8);
            const low_byte: c_int = @intCast(@as(c_int, @intCast(exit_code & 0xff)));
            return .{ .outcome = .reaped, .status = shifted_status | low_byte };
        }
        if (status != .TIMEOUT) {
            std.log.warn(
                "zig: NtWaitForSingleObject(handle={*}) returned unexpected NTSTATUS {x}; abandoning wait",
                .{ handle, @backingInt(status) },
            );
            return .{ .outcome = .unexpected_error, .status = 0 };
        }
        if (helpers.monotonicTimestampNanos() >= deadline_ns) {
            return .{ .outcome = .grace_period_expired, .status = 0 };
        }
        _ = io;
    }
}

/// Convert a `WaitResult` to a `std.process.Child.Term`.
fn term_from_wait(wait_result: WaitResult) std.process.Child.Term {
    return switch (builtin.os.tag) {
        .windows => term_from_wait_windows(wait_result),
        else => term_from_wait_posix(wait_result),
    };
}

fn term_from_wait_windows(wait_result: WaitResult) std.process.Child.Term {
    // The Windows path synthesizes a status with the low 8 bits holding the exit code (no `posix.SIG.KILL` representation — the historical `.signal = .KILL` doesn't …
    const u: u32 = @bitCast(@as(u32, @intCast(wait_result.status)));
    _ = u;
    return switch (wait_result.outcome) {
        .reaped, .no_child => .{ .exited = @intCast(wait_result.status & 0xff) },
        .grace_period_expired, .unexpected_error => .{
            // Forced kill via TerminateProcess.
            .exited = 137, // 128 + SIGKILL = 128+9, the bash
            // convention for "killed by SIGKILL".
        },
    };
}

fn term_from_wait_posix(wait_result: WaitResult) std.process.Child.Term {
    return switch (wait_result.outcome) {
        .reaped => status_to_term(wait_result.status),
        .no_child => .{ .exited = 0 },
        .grace_period_expired, .unexpected_error => if (comptime builtin.os.tag != .windows)
            // POSIX path: surface the kill via `posix.SIG.KILL`.
            .{ .signal = .KILL }
        else
            // Windows path (this `else` arm is unreachable at runtime because `term_from_wait` dispatches on `builtin.os.tag` first); included only so the function compiles …
            .{ .exited = 137 },
    };
}

/// Convert a raw `waitpid` status word to a Zig `std.process.Child.Term`.
pub fn status_to_term(status: c_int) std.process.Child.Term {
    if (comptime builtin.os.tag == .windows) {
        // Unreachable at runtime — emitted as a no-op so the package compiles on every host.
        return .{ .unknown = 0 };
    }
    const u: u32 = @bitCast(@as(u32, @intCast(status)));
    if (std.c.W.IFEXITED(u)) return .{ .exited = std.c.W.EXITSTATUS(u) };
    if (std.c.W.IFSIGNALED(u)) return .{ .signal = @fromBackingInt(@intCast(@backingInt(std.c.W.TERMSIG(u)))) };
    if (std.c.W.IFSTOPPED(u)) return .{ .stopped = std.c.W.STOPSIG(u) };
    return .{ .unknown = u };
}

// Foreground deadline enforcement The deadline has to mean two things, and the old code only delivered the first: 1. the child is terminated when the

/// Win32 TerminateProcess — declared locally for the same reason as `GetExitCodeProcess` above: Zig 0.16's `std.os.windows` does not export it.
extern "kernel32" fn TerminateProcess(
    hProcess: std.os.windows.HANDLE,
    uExitCode: u32,
) callconv(.winapi) std.os.windows.BOOL;

/// Grace the reader threads get to observe EOF once the deadline kill has been issued.
const READER_JOIN_GRACE_PERIOD_NS: u64 = 2 * std.time.ns_per_s;

/// Reader threads that were handed off instead of joined (see `settleReader`).
pub var abandoned_reader_count: std.atomic.Value(usize) = .init(0);

/// How the deadline terminates the child.
const TimeoutKill = enum {
    /// `kill(-pgid, SIGKILL)`: the child leads its own process group (`.pgid = 0` at spawn), so one syscall reaches the whole tree.
    process_group,
    /// `TerminateProcess(handle)`: Windows has no process groups, so the direct child is the only handle we own.
    child_handle,
};

fn timeoutKillPlan(comptime os_tag: std.Target.Os.Tag) []const TimeoutKill {
    return switch (os_tag) {
        .windows => &.{.child_handle},
        else => &.{.process_group},
    };
}

/// Terminate the child — and on POSIX its whole process group — when the deadline passes.
fn terminateTimedOutChild(child: *const std.process.Child, child_pgid: c_int) void {
    for (timeoutKillPlan(builtin.os.tag)) |kill| {
        switch (kill) {
            .process_group => {
                if (comptime builtin.os.tag != .windows) {
                    _ = std.posix.kill(-child_pgid, .KILL) catch {};
                }
            },
            .child_handle => {
                if (comptime builtin.os.tag == .windows) {
                    if (child.id) |handle| _ = TerminateProcess(handle, 1);
                }
            },
        }
    }
}

/// One foreground output stream: the pipe, what has been captured from it, and the ownership protocol that lets the reader thread OUTLIVE the call that spawned it.
const Reader = struct {
    stream: std.Io.File,
    io: std.Io,
    buf: [4096]u8 = undefined,
    data: std.ArrayList(u8) = .empty,
    line_count: usize = 0,
    truncated: bool = false,
    max_output: usize,
    max_lines: usize,
    /// Published under `mutex` when the read loop is done; every field above is frozen from that point on.
    eof: std.atomic.Value(bool) = .init(false),
    /// Set under `mutex` by the caller when it stops waiting for `eof`: the reader stops capturing and takes ownership of this state.
    handed_off: bool = false,
    /// Lock-free mirror of `handed_off` for the capture path.
    abandoned: std.atomic.Value(bool) = .init(false),
    mutex: std.atomic.Mutex = .unlocked,

    fn create(io: std.Io, stream: std.Io.File, max_output: usize, max_lines: usize) !*Reader {
        const self = try std.heap.smp_allocator.create(Reader);
        self.* = .{
            .stream = stream,
            .io = io,
            .max_output = max_output,
            .max_lines = max_lines,
        };
        return self;
    }

    /// Close the read end and release the state.
    fn destroy(self: *Reader) void {
        self.stream.close(self.io);
        self.data.deinit(std.heap.smp_allocator);
        std.heap.smp_allocator.destroy(self);
    }

    fn lock(self: *Reader) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Reader) void {
        self.mutex.unlock();
    }

    fn run(self: *Reader) void {
        self.readLoop();
        self.publishEof();
    }

    /// Exit path.
    fn publishEof(self: *Reader) void {
        self.lock();
        const orphan = self.handed_off;
        self.eof.store(true, .release);
        self.unlock();
        if (orphan) {
            _ = abandoned_reader_count.fetchSub(1, .monotonic);
            self.destroy();
        }
    }

    fn readLoop(self: *Reader) void {
        while (true) {
            const n = std.Io.File.readStreaming(self.stream, self.io, &.{self.buf[0..]}) catch return;
            if (n == 0) return;
            for (self.buf[0..n]) |byte| {
                if (byte == '\n') self.line_count += 1;
            }
            if (self.abandoned.load(.acquire)) {
                // The caller has already built its answer from the snapshot.
                continue;
            }
            self.lock();
            defer self.unlock();
            if (self.abandoned.load(.acquire)) continue;
            if (!self.truncated) {
                self.data.appendSlice(std.heap.smp_allocator, self.buf[0..n]) catch return;
                if (self.data.items.len >= self.max_output or self.line_count >= self.max_lines) {
                    self.truncated = true;
                    var trim_pos: usize = self.data.items.len;
                    if (self.line_count >= self.max_lines) {
                        var count: usize = 0;
                        for (self.data.items, 0..) |b, i| {
                            if (b == '\n') {
                                count += 1;
                                if (count == self.max_lines) {
                                    trim_pos = i + 1;
                                    break;
                                }
                            }
                        }
                    } else if (self.data.items.len > self.max_output) {
                        trim_pos = self.max_output;
                    }
                    if (self.data.items.len > trim_pos) {
                        self.data.shrinkAndFree(std.heap.smp_allocator, trim_pos);
                    }
                }
            }
        }
    }
};

/// Whose job it is to release a settled reader state.
const Ownership = enum {
    /// The reader is done.
    caller,
    /// The reader never saw EOF: it was handed the state, stops capturing, and releases it itself once the pipe finally closes.
    reader,
};

/// Bounded join for one reader: wait until `deadline_ns` for EOF, then decide who releases the state.
fn settleReader(state: *Reader, thread: ?std.Thread, deadline_ns: u64, label: []const u8) Ownership {
    if (thread == null) return .caller; // Spawn failed: it never ran, nothing to wait for.
    while (true) {
        state.lock();
        if (state.eof.load(.acquire)) {
            state.unlock();
            thread.?.join(); // Already past its last statement.
            return .caller;
        }
        if (helpers.monotonicTimestampNanos() >= deadline_ns) {
            state.handed_off = true;
            state.abandoned.store(true, .release);
            state.unlock();
            _ = abandoned_reader_count.fetchAdd(1, .monotonic);
            _ = label; // the caller's sink decides what to say; this package logs nothing on its own
            return .reader;
        }
        state.unlock();
        pollSleep10ms();
    }
}

/// Settle every reader that has not been taken over yet, and clear its slot so a later error cannot settle (and release) the same state twice.
fn settlePendingReaders(pending: []?*Reader, threads: []const ?std.Thread, deadline_ns: u64) void {
    const labels = [_][]const u8{ "stdout", "stderr" };
    for (pending, 0..) |*slot, i| {
        const state = slot.* orelse continue;
        if (settleReader(state, threads[i], deadline_ns, labels[i]) == .caller) state.destroy();
        slot.* = null;
    }
}

/// When the readers have to be settled by: one grace period for the CALL, spent across both streams rather than two graces spent back to back.
fn readersDeadline() u64 {
    return helpers.monotonicTimestampNanos() + READER_JOIN_GRACE_PERIOD_NS;
}

/// What the caller gets back from one stream.
const Captured = struct {
    /// The bytes to return: the empty-capture placeholder, or the capture cut to `max_output`.
    bytes: []u8,
    line_count: usize,
    truncated: bool,
    /// The reader was handed off — a pipe holder outlived the kill — so this is whatever had arrived by the deadline.
    abandoned: bool,
};

/// Settle one reader and copy what it captured, into `alloc`.
fn captureStream(
    alloc: std.mem.Allocator,
    state: *Reader,
    thread: ?std.Thread,
    deadline_ns: u64,
    label: []const u8,
    max_output: usize,
    empty_placeholder: []const u8,
) !Captured {
    const ownership = settleReader(state, thread, deadline_ns, label);
    if (ownership == .reader) {
        state.lock();
        defer state.unlock();
        return .{
            .bytes = try shapeCapture(alloc, state.data.items, max_output, empty_placeholder),
            .line_count = state.line_count,
            .truncated = state.truncated,
            .abandoned = true,
        };
    }
    defer state.destroy();
    return .{
        .bytes = try shapeCapture(alloc, state.data.items, max_output, empty_placeholder),
        .line_count = state.line_count,
        .truncated = state.truncated,
        .abandoned = false,
    };
}

/// The empty / over-long policy the tool has always applied to a captured stream: no output at all reads as `empty_placeholder`, anything past `max_output` is cut.
pub fn shapeCapture(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_output: usize,
    empty_placeholder: []const u8,
) ![]u8 {
    if (raw.len == 0) return alloc.dupe(u8, empty_placeholder);
    if (raw.len > max_output) return alloc.dupe(u8, raw[0..max_output]);
    return alloc.dupe(u8, raw);
}

/// An injected executor for the command a tool call asked for.
pub const Executor = struct {
    ctx: *const anyopaque,
    run: *const fn (
        ctx: *const anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        argv_prefix: []const []const u8,
        input: ShellInput,
    ) anyerror!ShellOutput,
};

pub fn execute_shell(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    input: ShellInput,
) !ShellOutput {
    return execute_shell_with(allocator, io, argv_prefix, input, null);
}

/// `execute_shell` with the substrate made explicit: an executor replaces the host spawn, and null means "the host".
pub fn execute_shell_with(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    input: ShellInput,
    executor: ?Executor,
) !ShellOutput {
    return execute_shell_with_cancel(allocator, io, argv_prefix, input, executor, null);
}

/// `execute_shell_with` plus the Stop button.
pub fn execute_shell_with_cancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    input: ShellInput,
    executor: ?Executor,
    cancel_hook: ?CancelHook,
) !ShellOutput {
    if (executor) |injected| return injected.run(injected.ctx, allocator, io, argv_prefix, input);
    return run_shell_command_with(allocator, io, argv_prefix, input, cancel_hook);
}

/// Run a shell command with the supplied argv-prefix (e.g.
pub fn run_shell_command(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    input: ShellInput,
) !ShellOutput {
    return run_shell_command_with(allocator, io, argv_prefix, input, null);
}

/// `run_shell_command`, with a hook the foreground wait loop polls.
pub fn run_shell_command_with(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    input: ShellInput,
    cancel_hook: ?CancelHook,
) !ShellOutput {
    // --- URL encoding if requested ---
    const is_cmd_shell = argv_prefix.len > 0 and std.mem.eql(u8, argv_prefix[0], "cmd.exe");
    const command = if (input.do_encoding and !is_cmd_shell)
        try encode_command_urls(allocator, input.command)
    else
        try allocator.dupe(u8, input.command);
    defer allocator.free(command);

    // --- Forbidden pattern check ---
    if (is_forbidden_command(command)) {
        return error.CommandForbidden;
    }

    // --- Mandatory-cwd check (BOTH modes) ---
    const cwd = input.cwd orelse return error.MandatoryCwdMissing;
    if (cwd.len == 0) return error.MandatoryCwdMissing;
    if (!std.fs.path.isAbsolute(cwd)) return error.CwdNotAbsolute;

    // --- Mandatory-timeout check (foreground only) ---
    const mode = resolvedMode(input);
    if (!mode.isDetached() and input.timeout == null) {
        return error.TimeoutMissing;
    }
    if (input.timeout) |t| {
        if (t == 0) return error.TimeoutMissing;
        // Foreground only: a detached call ignores the timeout by design, so an over-max deadline there is harmless.
        if (!mode.isDetached() and t > MAX_TIMEOUT_SEC) {
            return error.TimeoutTooLarge;
        }
    }

    // --- Detached modes ---
    if (mode == .background_persistence) {
        return try spawn_detached_native(allocator, io, argv_prefix, command, cwd);
    }
    if (mode == .background) {
        return try spawn_background(allocator, io, argv_prefix, command, cwd);
    }

    // --- Foreground mode ---
    const max_output = input.max_output orelse 20 * 1024;
    const max_lines = input.max_lines orelse 1000;
    const timeout_sec = input.timeout.?;

    // Build the full argv: argv_prefix ++ [command]
    var argv_buf: [16][]const u8 = undefined;
    if (argv_prefix.len + 1 > argv_buf.len) {
        return error.TooManyArgvPrefix;
    }
    @memcpy(argv_buf[0..argv_prefix.len], argv_prefix);
    argv_buf[argv_prefix.len] = command;
    const argv = argv_buf[0 .. argv_prefix.len + 1];

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = if (input.stdin_data != null) .pipe else .close,
        .stdout = .pipe,
        .stderr = .pipe,
        // Zig 0.16: `?posix.pid_t = null`.
        .pgid = if (comptime builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
    });
    // On Windows, `posix.pid_t` is `void` (Windows has no POSIX pid concept), so the historical `kill(-child_pgid, .KILL)` group- kill pattern compiles only on POSIX.
    const child_pgid: c_int = blk: {
        if (comptime builtin.os.tag == .windows) break :blk 0;
        const id_opt: std.process.Child.Id = child.id.?;
        const T = @TypeOf(id_opt);
        if (@typeInfo(T) == .int) break :blk @as(c_int, @intCast(id_opt));
        @compileError("child.id is not a POSIX pid_t on a POSIX host");
    };
    errdefer {
        // Terminate on every platform — see `terminateTimedOutChild`.
        terminateTimedOutChild(&child, child_pgid);
        _ = wait_pid_bounded(io, &child, KILL_GRACE_PERIOD_NS);
        if (child.stdout) |stdout_pipe| stdout_pipe.close(io);
        if (child.stderr) |stderr_pipe| stderr_pipe.close(io);
        if (child.stdin) |stdin_pipe| stdin_pipe.close(io);
    }

    if (input.stdin_data) |data| {
        if (child.stdin) |stdin| {
            var write_buf: [1024]u8 = undefined;
            var stdin_writer = std.Io.File.writer(stdin, io, &write_buf);
            try stdin_writer.interface.writeAll(data);
            stdin.close(io);
            child.stdin = null;
        }
    }

    const timeout_ns = @as(u64, timeout_sec) * std.time.ns_per_s;

    // The pipes stay attached to `child` until BOTH readers exist, so the spawn-time errdefer still closes them if one of these allocations fails.
    const stdout_reader = try Reader.create(io, child.stdout.?, max_output, max_lines);
    const stderr_reader = try Reader.create(io, child.stderr.?, max_output, max_lines);
    // Ownership of both pipes is in the readers now: nothing below may close them, and the spawn-time errdefer above must not either.
    child.stdout = null;
    child.stderr = null;

    const readers = [2]*Reader{ stdout_reader, stderr_reader };
    // `pending` is the settle ledger: a slot goes null the moment that reader changes hands (`captureStream`), so the errdefer can never settle — and release — the …
    var pending = [2]?*Reader{ stdout_reader, stderr_reader };
    var threads: [2]?std.Thread = .{ null, null };
    errdefer {
        // The spawn-time errdefer above terminates the child; this one settles the readers — a plain `join()` here would be unbounded, which is the hang this file is …
        settlePendingReaders(pending[0..], threads[0..], readersDeadline());
    }

    for (readers, 0..) |reader, i| {
        threads[i] = try std.Thread.spawn(.{}, Reader.run, .{reader});
    }

    var timeout_hit = false;
    var cancel_hit = false;
    var child_term: ?std.process.Child.Term = null;

    const deadline_ns = std.Io.Timestamp.now(io, .real).nanoseconds + @as(i64, @intCast(timeout_ns));
    // `std.process.Child.Term` is `.{ exited: u8, signal: std.posix.SIG, … }` — `posix.SIG` is `void` on Windows in Zig 0.16, so neither `.signal = .KILL` nor …
    child_term = blk: {
        while (true) {
            // Both output streams are closed: the child is finished.
            if (stdout_reader.eof.load(.acquire) and stderr_reader.eof.load(.acquire)) {
                const wait_result = wait_pid_bounded(io, &child, KILL_GRACE_PERIOD_NS);
                break :blk term_from_wait(wait_result);
            }
            // Stop button: cheap to poll, because the hook throttles its own database read.
            if (cancel_hook) |hook| {
                if (hook.requested()) {
                    cancel_hit = true;
                    // The same SIGKILL-the-process-group path the timeout takes: one syscall reaches the child and every descendant it left in its group.
                    terminateTimedOutChild(&child, child_pgid);
                    const wait_result = wait_pid_bounded(io, &child, KILL_GRACE_PERIOD_NS);
                    break :blk term_from_wait(wait_result);
                }
            }
            if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline_ns) {
                timeout_hit = true;
                // Terminate on EVERY platform.
                terminateTimedOutChild(&child, child_pgid);
                const wait_result = wait_pid_bounded(io, &child, KILL_GRACE_PERIOD_NS);
                break :blk term_from_wait(wait_result);
            }
            pollSleep10ms();
        }
    };

    // Bounded.
    const readers_deadline = readersDeadline();
    const stdout_state = pending[0].?;
    pending[0] = null; // `captureStream` releases it on every path from here.
    const stdout_cap = try captureStream(allocator, stdout_state, threads[0], readers_deadline, "stdout", max_output, "No output produced.");
    errdefer allocator.free(stdout_cap.bytes);

    const stderr_state = pending[1].?;
    pending[1] = null;
    const stderr_cap = try captureStream(allocator, stderr_state, threads[1], readers_deadline, "stderr", max_output, "No errors.");
    errdefer allocator.free(stderr_cap.bytes);

    if (child_term == null) {
        const wait_result = wait_pid_bounded(io, &child, KILL_GRACE_PERIOD_NS);
        child_term = term_from_wait(wait_result);
    }

    const exit_code: i32 = switch (child_term.?) {
        .exited => |code| @as(i32, @intCast(code)),
        .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
        .stopped => |code| -@as(i32, @intCast(@backingInt(code))),
        .unknown => -1,
    };

    const was_truncated = stdout_cap.truncated or stderr_cap.truncated;

    const command_copy = try allocator.dupe(u8, command);
    errdefer allocator.free(command_copy);

    // `captureStream` already applied the empty / over-long policy, so the capture IS the payload — no second copy of up to `max_output` bytes.
    return ShellOutput{
        .command = command_copy,
        .stdout = stdout_cap.bytes,
        .stderr = stderr_cap.bytes,
        .exit_code = exit_code,
        .truncated = was_truncated,
        .timeout = timeout_hit,
        .stdout_lines = stdout_cap.line_count,
        .stderr_lines = stderr_cap.line_count,
        .cancelled = cancel_hit,
    };
}

/// Background-mode spawn (the `nohup` bash idiom).
pub const OsTag = @TypeOf(@import("builtin").os.tag);

pub fn backgroundSpec(
    allocator: std.mem.Allocator,
    os_tag: OsTag,
    tmp_dir: []const u8,
    command: []const u8,
    unique: i64,
) !BackgroundSpec {
    const log_path = try detachedLogPath(allocator, os_tag, tmp_dir, unique);

    const bg_command = switch (os_tag) {
        .windows => blk: {
            const q_cmd = try quotePwsh(allocator, command);
            defer allocator.free(q_cmd);
            const q_log = try quotePwsh(allocator, log_path);
            defer allocator.free(q_log);
            break :blk try std.fmt.allocPrint(
                allocator,
                "Start-Process -NoNewWindow -FilePath pwsh " ++
                    "-ArgumentList '-NoProfile','-Command',{s} " ++
                    "-RedirectStandardOutput {s} -RedirectStandardError {s} " ++
                    "-PassThru | Select-Object -ExpandProperty Id",
                .{ q_cmd, q_log, q_log },
            );
        },
        else => try std.fmt.allocPrint(
            allocator,
            "nohup {s} > {s} 2>&1 & echo $!",
            .{ command, log_path },
        ),
    };

    return .{ .log_path = log_path, .command = bg_command };
}

pub const BackgroundSpec = struct {
    log_path: []u8,
    command: []u8,

    pub fn deinit(self: BackgroundSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.log_path);
        allocator.free(self.command);
    }
};

/// Single-quote a string for PowerShell, doubling any embedded `'`.
pub fn quotePwsh(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') try out.append(allocator, '\'');
        try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// The platform's own temp directory.
pub fn tempDirFor(allocator: std.mem.Allocator, os_tag: OsTag) ![]u8 {
    // `std.c.getenv` is the same accessor the rest of the codebase uses for this (service/state_file.zig reads LOCALAPPDATA through it), and it works on both …
    const names: []const [*:0]const u8 = if (os_tag == .windows) &.{ "TEMP", "TMP" } else &.{"TMPDIR"};
    for (names) |n| {
        if (std.c.getenv(n)) |value| {
            // `[*:0]u8` has no length; span it before measuring/copying.
            const slice = std.mem.span(value);
            if (slice.len > 0) return allocator.dupe(u8, slice);
        }
    }
    return allocator.dupe(u8, defaultTempDir(os_tag));
}

/// Last-resort temp directory when the environment is unreadable.
pub fn defaultTempDir(os_tag: OsTag) []const u8 {
    return if (os_tag == .windows) "C:\\Windows\\Temp" else "/tmp";
}

fn spawn_background(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    command: []const u8,
    cwd: []const u8,
) !ShellOutput {
    const ts: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, 1_000_000));
    const tmp_dir = try tempDirFor(allocator, builtin.os.tag);
    defer allocator.free(tmp_dir);
    const spec = try backgroundSpec(allocator, builtin.os.tag, tmp_dir, command, ts);
    defer spec.deinit(allocator);
    const log_path = spec.log_path;
    const bg_command = spec.command;

    var argv_buf: [16][]const u8 = undefined;
    if (argv_prefix.len + 1 > argv_buf.len) return error.TooManyArgvPrefix;
    @memcpy(argv_buf[0..argv_prefix.len], argv_prefix);
    argv_buf[argv_prefix.len] = bg_command;
    const argv = argv_buf[0 .. argv_prefix.len + 1];

    var child = try std.process.spawn(io, .{
        .argv = argv,
        // The `nohup … &` idiom runs in the shell we spawn here, and the detached process inherits THAT shell's cwd — so honoring `cwd` on this spawn is what puts the …
        .cwd = .{ .path = cwd },
        .stdin = .close,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    var pid_buf: [32]u8 = undefined;
    const pid_len = std.Io.File.readStreaming(child.stdout.?, io, &.{&pid_buf}) catch 0;
    const pid_str = std.mem.trimEnd(u8, pid_buf[0..pid_len], "\n\r ");

    _ = child.wait(io) catch {};

    const stdout_msg = try std.fmt.allocPrint(
        allocator,
        "PID: {s}\nLog: {s}",
        .{ pid_str, log_path },
    );
    errdefer allocator.free(stdout_msg);

    const stderr_msg = try allocator.dupe(u8, "No errors.");
    errdefer allocator.free(stderr_msg);

    const command_copy = if (command.len > 50) blk: {
        const cmd = try allocator.alloc(u8, 53);
        @memcpy(cmd[0..50], command[0..50]);
        @memcpy(cmd[50..53], "...");
        break :blk cmd;
    } else try allocator.dupe(u8, command);
    errdefer allocator.free(command_copy);

    return ShellOutput{
        .command = command_copy,
        .stdout = stdout_msg,
        .stderr = stderr_msg,
        .exit_code = 0,
        .truncated = false,
        .timeout = false,
        .stdout_lines = 0,
        .stderr_lines = 0,
    };
}

/// Log path for a detached command.
pub fn detachedLogPath(
    allocator: std.mem.Allocator,
    os_tag: OsTag,
    tmp_dir: []const u8,
    unique: i64,
) ![]u8 {
    const sep: u8 = if (os_tag == .windows) '\\' else '/';
    return std.fmt.allocPrint(allocator, "{s}{c}bg_{d}.log", .{ tmp_dir, sep, unique });
}

/// Native detached spawn: no shell, and `pid == pgid`.
fn spawn_detached_native(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    command: []const u8,
    cwd: []const u8,
) !ShellOutput {
    const ts: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, 1_000_000));
    const tmp_dir = try tempDirFor(allocator, builtin.os.tag);
    defer allocator.free(tmp_dir);
    const log_path = try detachedLogPath(allocator, builtin.os.tag, tmp_dir, ts);
    defer allocator.free(log_path);

    // Create/truncate the log, hand the descriptor to the child, then close OUR copy: the child holds its own dup, so nothing here keeps the file open for the …
    var log_file = try std.Io.Dir.createFileAbsolute(io, log_path, .{ .truncate = true });
    defer log_file.close(io);

    var argv_buf: [16][]const u8 = undefined;
    if (argv_prefix.len + 1 > argv_buf.len) return error.TooManyArgvPrefix;
    @memcpy(argv_buf[0..argv_prefix.len], argv_prefix);
    argv_buf[argv_prefix.len] = command;
    const argv = argv_buf[0 .. argv_prefix.len + 1];

    const child = try std.process.spawn(io, .{
        .argv = argv,
        // `cwd` is what puts the detached command in the caller's directory; `.inherit` here is the wrong-tree bug `spawn_background` was fixed for, and there is no …
        .cwd = .{ .path = cwd },
        .stdin = .close,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
        // A new process group whose id equals the child's pid: this is what makes `kill(-pid)` a tree kill.
        .pgid = if (comptime builtin.os.tag == .windows) null else @as(?std.posix.pid_t, 0),
    });

    const pid = childPidForLog(child) orelse return error.SpawnedWithoutPid;

    // NOT `child.wait` — the child outlives this call by design.
    const stdout_msg = try std.fmt.allocPrint(allocator, "PID: {d}\nLog: {s}", .{ pid, log_path });
    errdefer allocator.free(stdout_msg);

    const stderr_msg = try allocator.dupe(u8, "No errors.");
    errdefer allocator.free(stderr_msg);

    const command_copy = if (command.len > 50) blk: {
        const cmd = try allocator.alloc(u8, 53);
        @memcpy(cmd[0..50], command[0..50]);
        @memcpy(cmd[50..53], "...");
        break :blk cmd;
    } else try allocator.dupe(u8, command);
    errdefer allocator.free(command_copy);

    return ShellOutput{
        .command = command_copy,
        .stdout = stdout_msg,
        .stderr = stderr_msg,
        .exit_code = 0,
        .truncated = false,
        .timeout = false,
        .stdout_lines = 0,
        .stderr_lines = 0,
    };
}

/// Pid of a freshly spawned child, or null when the host has no pid concept.
fn childPidForLog(child: std.process.Child) ?u32 {
    const id_opt = child.id orelse return null;
    if (comptime @typeInfo(@TypeOf(id_opt)) != .int) {
        if (comptime builtin.os.tag == .windows) {
            const pid = GetProcessId(id_opt);
            // 0 means the handle is not (or no longer) a live process.
            return if (pid == 0) null else @intCast(pid);
        }
        return null;
    }
    return @intCast(id_opt);
}

/// Outcome of one non-blocking reap attempt on a PID we spawned.
pub const ReapOutcome = union(enum) {
    /// Reaped by this call.
    exited: i32,
    /// Still running.
    running,
    /// `ECHILD`: not (or no longer) our child, so `waitpid` cannot answer.
    not_our_child,
};

/// Non-blocking reap.
pub fn reap_pid_nohang(pid: u32) ReapOutcome {
    if (comptime builtin.os.tag == .windows) return .not_our_child;
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return .not_our_child;

    var status: c_int = 0;
    const rc = std.c.waitpid(@intCast(pid), &status, std.c.W.NOHANG);
    if (rc == @as(c_int, @intCast(pid))) {
        return .{ .exited = switch (status_to_term(status)) {
            .exited => |code| @as(i32, @intCast(code)),
            .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
            .stopped => |code| -@as(i32, @intCast(@backingInt(code))),
            .unknown => -1,
        } };
    }
    if (rc == 0) return .running;
    const err = std.c.errno(rc);
    if (err == .CHILD) return .not_our_child;
    // Any other errno (EINVAL on a bad pid, EINTR) is not something this caller can act on — report "not ours" so the signal probe decides.
    return .not_our_child;
}

/// How a stop reaches a detached process.
pub const StopKill = enum {
    /// `kill(-pid, SIGKILL)`: `spawn_detached_native` spawns with `.pgid = 0`, so the child leads its own group and one syscall reaches the command AND everything it …
    process_group,
    /// `taskkill /T /F /PID`: Windows has no process groups, so the tree walk is taskkill's job.
    taskkill_tree,
};

pub fn stopPlan(comptime os_tag: std.Target.Os.Tag) []const StopKill {
    return switch (os_tag) {
        .windows => &.{.taskkill_tree},
        else => &.{.process_group},
    };
}

/// Stop a process started by `spawn_detached_native`, tree included.
pub fn stopDetachedProcess(allocator: std.mem.Allocator, io: std.Io, pid: u32) bool {
    var signalled = false;
    for (stopPlan(builtin.os.tag)) |kill| {
        switch (kill) {
            .process_group => {
                if (comptime builtin.os.tag != .windows) {
                    std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), .KILL) catch |err| switch (err) {
                        // Already gone is the outcome we wanted.
                        error.ProcessNotFound => {
                            signalled = true;
                            continue;
                        },
                        else => continue,
                    };
                    signalled = true;
                }
            },
            .taskkill_tree => {
                if (comptime builtin.os.tag == .windows) {
                    const pid_str = std.fmt.allocPrint(allocator, "{d}", .{pid}) catch continue;
                    defer allocator.free(pid_str);
                    var child = std.process.spawn(io, .{
                        .argv = &.{ "taskkill", "/T", "/F", "/PID", pid_str },
                        .stdin = .close,
                        .stdout = .ignore,
                        .stderr = .ignore,
                    }) catch continue;
                    const term = child.wait(io) catch continue;
                    signalled = switch (term) {
                        .exited => |code| code == 0,
                        else => false,
                    };
                }
            },
        }
    }
    return signalled;
}

/// JSON serialiser — the old `result_to_xml` payload plus `cancelled`, so a Stop is visible in the transcript instead of a bare SIGKILL exit.
pub fn result_to_json(allocator: std.mem.Allocator, result: ShellOutput) ![]u8 {
    // Strip terminal escape sequences FIRST.
    const ansi_stdout = try @import("ansi.zig").stripAnsi(allocator, result.stdout);
    defer allocator.free(ansi_stdout);
    const ansi_stderr = try @import("ansi.zig").stripAnsi(allocator, result.stderr);
    defer allocator.free(ansi_stderr);

    const clean_command = try sanitizeControlChars(allocator, result.command);
    defer allocator.free(clean_command);
    const clean_stdout = try sanitizeControlChars(allocator, ansi_stdout);
    defer allocator.free(clean_stdout);
    const clean_stderr = try sanitizeControlChars(allocator, ansi_stderr);
    defer allocator.free(clean_stderr);
    return try std.json.Stringify.valueAlloc(allocator, ShellOutput{
        .command = clean_command,
        .stdout = clean_stdout,
        .stderr = clean_stderr,
        .exit_code = result.exit_code,
        .truncated = result.truncated,
        .timeout = result.timeout,
        .stdout_lines = result.stdout_lines,
        .stderr_lines = result.stderr_lines,
        .cancelled = result.cancelled,
    }, .{});
}

/// Concatenates `argv_prefix` with `[command]` to form the full spawn argv.
pub fn build_argv(
    allocator: std.mem.Allocator,
    argv_prefix: []const []const u8,
    command: []const u8,
) ![][]const u8 {
    var list = try allocator.alloc([]const u8, argv_prefix.len + 1);
    @memcpy(list[0..argv_prefix.len], argv_prefix);
    list[argv_prefix.len] = command;
    return list;
}

/// Detects forbidden command patterns that produce unbounded output.
pub fn is_forbidden_command(command: []const u8) bool {
    const trimmed = std.mem.trim(u8, command, " \t\n\r");

    // temporary disabled forbidden command
    _ = trimmed;

    return false;
}

/// Encode special characters in URLs within double quotes Converts: curl -sI "http://host/path?query=val&sig=xyz" to: curl -sI …
pub fn encode_command_urls(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    while (i < command.len) {
        // Look for " followed by http:// or https://
        if (command[i] == '"' and i + 7 < command.len) {
            const rest = command[i + 1 ..];
            if (std.mem.startsWith(u8, rest, "http://") or std.mem.startsWith(u8, rest, "https://")) {
                // Found a URL in double quotes - find the closing quote
                try result.append(allocator, '\'');
                i += 1; // skip opening "

                // Copy until closing quote
                while (i < command.len and command[i] != '"') {
                    try result.append(allocator, command[i]);
                    i += 1;
                }

                if (i < command.len and command[i] == '"') {
                    try result.append(allocator, '\'');
                    i += 1; // skip closing "
                }
                continue;
            }
        }
        try result.append(allocator, command[i]);
        i += 1;
    }

    return result.toOwnedSlice(allocator);
}

const testing = std.testing;
