// zig — unified shell-exec tool, merged from bash.zig + pwsh.zig.
const std = @import("std");
const builtin = @import("builtin");
const shell = @import("shell_core.zig");
const schemas = @import("tool.zig");

const AgentTool = schemas.AgentTool;

/// Canonical input type — alias so the wire schema is identical to the old `bash` / `pwsh` tools.
pub const CommandInput = shell.ShellInput;

/// Canonical output type — alias so the JSON payload is identical to the old `bash` / `pwsh` tools.
pub const CommandOutput = shell.ShellOutput;

/// argv-prefix for the POSIX shell: `bash -c <command>`.
pub const COMMAND_BASH_PREFIX: []const []const u8 = &.{ "bash", "-c" };

/// argv-prefix for PowerShell Core: `pwsh -NoProfile -NonInteractive -Command <script>`.
pub const COMMAND_PWSH_PREFIX: []const []const u8 = &.{
    "pwsh", "-NoProfile", "-NonInteractive", "-Command",
};

/// argv-prefix for the Windows fallback shell: `cmd.exe /c <command>`.
pub const COMMAND_CMD_PREFIX: []const []const u8 = &.{
    "cmd.exe", "/c",
};

/// Run a shell command on the host-appropriate shell: `pwsh` on Windows (with a `cmd.exe` retry when pwsh is missing), `bash` everywhere else.
pub fn execute_command(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: CommandInput,
) !CommandOutput {
    return execute_command_with(allocator, io, input, null);
}

/// `execute_command` with the execution substrate made explicit.
pub fn execute_command_with(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: CommandInput,
    executor: ?shell.Executor,
) !CommandOutput {
    return execute_command_with_cancel(allocator, io, input, executor, null);
}

/// `execute_command_with` plus the Stop button: the foreground wait loop polls it and SIGKILLs the child's process group.
pub fn execute_command_with_cancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: CommandInput,
    executor: ?shell.Executor,
    cancel_hook: ?shell.CancelHook,
) !CommandOutput {
    if (builtin.os.tag == .windows) {
        // Phase 1 (cmd fallback) is foreground-only: background keeps the historical pwsh path (spawn_background's nohup idiom + the D8 Start-Process TODO in shell.zig).
        if (input.background) {
            return shell.execute_shell_with_cancel(allocator, io, COMMAND_PWSH_PREFIX, input, executor, cancel_hook);
        }
        const pwsh_out = shell.execute_shell_with_cancel(allocator, io, COMMAND_PWSH_PREFIX, input, executor, cancel_hook) catch |err| {
            // Retry ONLY on a missing binary.
            if (err != error.FileNotFound) return err;
            return try shell.execute_shell_with_cancel(allocator, io, COMMAND_CMD_PREFIX, input, executor, cancel_hook);
        };
        return pwsh_out;
    } else {
        return shell.execute_shell_with_cancel(allocator, io, COMMAND_BASH_PREFIX, input, executor, cancel_hook);
    }
}

/// JSON payload formatter — same 8-field shape as the old `bash_result_to_string` / `pwsh_result_to_string`.
pub const command_result_to_json = shell.result_to_json;

pub const command_tool_system_prompt =
    \\## Command Tool — Behavior
    \\Host picks the shell: `bash` on Linux/macOS, `pwsh` on Windows (silent `cmd.exe /c` fallback when pwsh is missing).
    \\Do NOT prefix commands with a shell `timeout` utility — `timeout` (required, max 600) is the only deadline. Bound output with `| head -n <N>` / `| tail -n <N>` (bash) or `| Select-Object -First <N>` (pwsh).
    \\Pick `mode` deliberately — it is the difference between blocking your turn and not: `foreground` (default, returns the output inline), `background` (detaches AND queues you a message when it exits — use it for a long build, a test run, a migration), `background_persistence` (detaches and stays SILENT — use it for a server, an API, a dev server or a watcher, then read and stop it with `process`). A long-running process is ONE `background_persistence` call plus one `foreground` call per request; never a hand-rolled detach inside `command` (`&`, `nohup`, `setsid`, `disown`, `Start-Process`, `-RedirectStandardOutput`) and never start + request + query bundled into a single call — `process` cannot see such a process, and a `foreground` call would block until the deadline kills the server. Under cmd.exe: no `| head -n`, use cmd syntax (dir / where / type / %VAR% / && / double-quoted URLs).
    \\Set `is_stop=true` to end YOUR turn after this call: the command still runs and any `background=true` process keeps running, but the loop returns to the user instead of calling the model again. Put your final answer in the message content — a `tool_calls` turn normally carries none, so without it the turn ends on a bare tool card.
    \\
;

pub const command_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "command",
        .description =
        \\Run one shell command; return stdout, stderr, exit_code, truncated, timeout.
        \\Host picks the shell: `bash -c` on Linux/macOS, `pwsh -NoProfile -NonInteractive -Command` on Windows (silent `cmd.exe /c` fallback when pwsh is missing; background=true fails there instead of detaching).
        \\
        \\## Rules (enforced in code — violations return errors)
        \\- `timeout`: REQUIRED, the ONLY deadline. No shell `timeout` prefix — do not add one.
        \\- Bound output: `| head -n <N>` / `| tail -n <N>` (bash) or `| Select-Object -First <N>` (pwsh); under cmd.exe use max_lines / findstr / more.
        \\- Code/text discovery is NOT a `command` job: use the `search` tool (it has `context`/`after_context`, `ignore_case`, `invert`, `count_only`, `max_results` — the flags you would reach for), `glob` for file NAMES, `read_file` for a known path. Do not grep the tree with `rg`/`grep`/`find` inside this tool.
        \\- No unbounded output, no destructive commands. Long work goes in `mode` (see below).
        \\- Web fetch: use the `agent-browser` CLI.
        \\- End your turn with `is_stop=true`; kills nothing.
        \\
        \\## Servers and other long-running processes
        \\Anything that does not exit on its own (API, dev server, worker): ONE `mode="background_persistence"` call with the plain start command (`go run ./cmd/api`) — it returns a PID + log path and frees your turn — then ONE `foreground` call per thing you do to it (`curl` the endpoint, the query, reading the log), and `process` to read or stop it.
        \\Never detach by hand in `command` (`&`, `nohup`, `setsid`, `disown`, `Start-Process`, `-RedirectStandardOutput`): `process` cannot see such a process, so you can neither read nor stop it, and `foreground` kills it at the deadline anyway. Never bundle start + request + query into one call — when it fails you cannot tell which step broke.
        \\
        \\## Platform notes
        \\Install pwsh via `winget install Microsoft.PowerShell` (Windows) or brew/snap (macOS/Linux); without it, spawning a command fails with `FileNotFound`. Under cmd.exe: double-quote URLs, `%NAME%` env vars, `&&` chaining, `dir` / `where` / `type`.
        \\
        \\## Lenient types
        \\Numbers (`timeout`, `max_output`, `max_lines`) accept JSON numbers or numeric strings; a stray trailing `</fieldname>` is auto-stripped. Booleans accept a JSON bool or `"true"` / `"false"`. A real mismatch returns an `invalid field` error naming the field.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "command",
                    .type = "string",
                    .description =
                    \\Command to execute. Do NOT prefix it with a shell `timeout N` — the `timeout` field is the deadline.
                    ,
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description =
                    \\REQUIRED. Absolute working directory — the directory the command runs IN, e.g. "/home/you/project".
                    \\Omitting it returns `MandatoryCwdMissing`; a relative one returns `CwdNotAbsolute`. Without one the shell inherits the SERVER's directory and the command silently acts on the wrong tree.
                    ,
                },
                .{
                    .name = "timeout",
                    .type = "number",
                    .description =
                    \\REQUIRED. Wall-clock seconds before the process is killed (SIGKILL / TerminateProcess). 1–600 only: omitted or 0 returns `TimeoutMissing`, above 600 returns `TimeoutTooLarge`.
                    \\This is a FIELD, not a command prefix: the shell `timeout` utility inside `command` does nothing useful — it is not the deadline this field is, and the field already does the job.
                    \\Seconds for `ls` / `cat` / `git status`; minutes for a build or a test suite. A foreground command holds your turn exactly that long — use a detached `mode` for longer work.
                    ,
                },
                .{
                    .name = "max_output",
                    .type = "number",
                    .description =
                    \\Maximum stdout+stderr bytes per stream. Default: 20480 (20 KiB). Output over the limit is truncated at read-time to protect the LLM context window. Raise it for `cat` of a large file or `head -n 1` of a minified one — a single line can exceed 20 KiB.
                    ,
                },
                .{
                    .name = "stdin_data",
                    .type = "string",
                    .description = "Optional stdin input for the ",
                },
                .{
                    .name = "mode",
                    .type = "string",
                    .description =
                    \\How this command relates to your turn. Default: "foreground".
                    \\- "foreground": runs now, output inline; REQUIRES timeout (1-600). Short work only (ls, cat, git status, rg, a quick build) — a server here is killed at the deadline.
                    \\- "background": detaches and QUEUES you a message when it exits. Bounded work you must be told about: a long build, a test run, a migration. A server reports only its death.
                    \\- "background_persistence": detaches and stays SILENT. A server, API, dev server or watcher — read it and stop it with `process`. A bounded job here is never reported as finished.
                    \\Both detached modes ignore `timeout` and return a PID + log path; they are the ONLY correct way to start a server — never hand-roll a detach (`&`, `nohup`, `Start-Process`).
                    ,
                },
                .{
                    .name = "background",
                    .type = "boolean",
                    .description =
                    \\LEGACY alias for mode="background" (true) / mode="foreground" (false). Prefer `mode`, which also expresses "detach and stay silent". Passing it with mode="foreground" is rejected.
                    ,
                },
                .{
                    .name = "is_stop",
                    .type = "boolean",
                    .description =
                    \\End YOUR turn after this call. This is not a cancel: nothing is killed, and a `background=true` process from the same call keeps running.
                    \\Put your final answer in the message content of this same message — a `tool_calls` turn carries no prose, so the turn would otherwise end on a bare tool card.
                    \\Set it for "start the dev server, then stop" or when the work is finished; leave it false to keep going.
                    ,
                },
                .{
                    .name = "max_lines",
                    .type = "number",
                    .description = "Maximum lines captured from stdout/stderr. Default: 1000; beyond it output is truncated and stdout_lines/stderr_lines give the true total.",
                },
                .{
                    .name = "do_encoding",
                    .type = "boolean",
                    .description =
                    \\Encode URLs in double quotes by converting them to single quotes — for curl/wget URLs containing ? and &.
                    \\Example: curl -sI "https://host/p?q=1&s=2" becomes curl -sI 'https://host/p?q=1&s=2'.
                    \\Skipped under the cmd.exe fallback (single quotes are literal).
                    ,
                },
            },
            .required = &.{ "command", "cwd", "timeout" },
        },
        .system_prompt = command_tool_system_prompt,
    },
};

// Inline tests — schema shape (existing bash/pwsh tests are NOT duplicated here; bash_test.zig + the pwsh.zig inline tests keep covering the shim

const testing = std.testing;
