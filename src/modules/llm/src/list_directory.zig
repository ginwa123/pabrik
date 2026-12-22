//! src/modules/agent/tools/zig Agent tool: list first-level entries in a directory (like `ls <path>`).

const std = @import("std");
const schemas = @import("tool.zig");
const AgentTool = schemas.AgentTool;
const ToolProperty = schemas.ToolProperty;
const ToolParameters = schemas.ToolParameters;
const AgentToolFunction = schemas.AgentToolFunction;
const git_hardening = @import("git_hardening.zig");

/// Per-entry result returned by the iterator.
pub const Entry = struct {
    name: []const u8,
    /// Absolute path, e.g. `/home/user/project/src/main.zig`.
    path: []const u8,
    is_directory: bool,
    is_symlink: bool,
};

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| {
        allocator.free(e.name);
        allocator.free(e.path);
    }
    allocator.free(entries);
}

/// `dir_path_abs` MUST be an absolute path.
pub fn execute_list_directory(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path_abs: []const u8,
    hidden: bool,
    respect_ignore_files: bool,
) ![]Entry {
    // Defence in depth — `openDirAbsolute` below asserts `path.isAbsolute(...)`, and that assert is `unreachable` in a Debug build: it panics and aborts the whole …
    if (!std.fs.path.isAbsolute(dir_path_abs)) return error.PathNotAbsolute;

    var entries = std.ArrayList(Entry).empty;
    errdefer {
        for (entries.items) |e| {
            allocator.free(e.name);
            allocator.free(e.path);
        }
        entries.deinit(allocator);
    }

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path_abs, .{ .iterate = true }) catch {
        return error.PathNotFound;
    };
    defer std.Io.Dir.close(dir, io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        const name = entry.name;
        if (name.len == 0) break;

        // Skip hidden files/folders unless caller asked for them.
        if (!hidden and name.len > 0 and name[0] == '.') continue;

        const is_dir = entry.kind == .directory;
        const is_link = entry.kind == .sym_link;
        const is_file = entry.kind == .file;

        if (!is_dir and !is_file) continue;

        // Gitignore check (when enabled).
        if (respect_ignore_files) {
            const git_result = std.process.run(allocator, io, .{
                .argv = &(git_hardening.git_prefix ++ .{ "-C", dir_path_abs, "check-ignore", name }),
            }) catch blk: {
                break :blk std.process.RunResult{
                    .term = .{ .exited = 128 },
                    .stdout = &[_]u8{},
                    .stderr = &[_]u8{},
                };
            };
            defer allocator.free(git_result.stdout);
            defer allocator.free(git_result.stderr);
            if (git_result.term.exited == 0) continue; // gitignored → skip
        }

        const entry_name = allocator.dupe(u8, name) catch continue;
        const full_path = std.fs.path.join(allocator, &.{ dir_path_abs, name }) catch {
            allocator.free(entry_name);
            continue;
        };

        entries.append(allocator, Entry{
            .name = entry_name,
            .path = full_path,
            .is_directory = is_dir,
            .is_symlink = is_link,
        }) catch {
            allocator.free(entry_name);
            allocator.free(full_path);
            continue;
        };
    }

    // Sort: directories first, then files, alphabetically.
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            if (a.is_directory != b.is_directory) return a.is_directory;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);

    return entries.toOwnedSlice(allocator);
}

/// JSON payload mirrors the old `<directory_listing>` envelope 1:1: `path`, `count`, and `entries` (one object per former `<file>` / `<directory>` tag with …
pub const ListDirectoryEntryJSON = struct {
    name: []const u8,
    path: []const u8,
    is_directory: bool,
    is_symlink: bool,
};

pub const ListDirectoryJSON = struct {
    path: []const u8,
    count: usize,
    entries: []ListDirectoryEntryJSON,
};

pub fn toJSON(allocator: std.mem.Allocator, entries: []const Entry, dir_path: []const u8) ![]u8 {
    const items = try allocator.alloc(ListDirectoryEntryJSON, entries.len);
    defer allocator.free(items);
    for (entries, 0..) |e, i| {
        items[i] = .{
            .name = e.name,
            .path = e.path,
            .is_directory = e.is_directory,
            .is_symlink = e.is_symlink,
        };
    }
    return try std.json.Stringify.valueAlloc(allocator, ListDirectoryJSON{
        .path = dir_path,
        .count = entries.len,
        .entries = items,
    }, .{});
}

/// Tool definition for the LLM-facing API.
pub const list_directory_tool_system_prompt =
    \\## List Directory Tool — Behavior
    \\Use `list_directory` to list first-level entries in a directory (like `ls`).
    \\- `cwd` is REQUIRED: the absolute directory this call works in. `path` is the directory to list, absolute or relative to `cwd` (default: `cwd` itself).
    \\- Respects `.gitignore`. Set `hidden=true` to include dotfiles.
    \\- Use to explore project structure before diving into files.
    \\
;

pub const list_directory_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "list_directory",
        .description =
        \\List first-level entries in a directory (like `ls <path>`) — the non-recursive companion to `glob`.
        \\
        \\Sorted: directories first, then files, alphabetically. The payload is
        \\{path, count, entries:[{name, path, is_directory, is_symlink}]}, and every
        \\entry's `path` is absolute.
        \\
        \\Respects `.gitignore` by default. Hidden entries (starting with `.`) are skipped
        \\unless `hidden=true`.
        \\
        \\`cwd` is REQUIRED and must be absolute. `path` may be relative — resolved against
        \\`cwd` — or absolute, in which case it is used as-is.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "path",
                    .type = "string",
                    .description = "Directory to list. Absolute, or relative to `cwd`. Default: `cwd` itself.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute path to the directory this call works in. Pass the tree you are actually editing (your worktree root, NOT the server's directory).",
                },
                .{
                    .name = "hidden",
                    .type = "boolean",
                    .description = "Include hidden files/folders (starting with .). Default: false.",
                },
                .{
                    .name = "respect_ignore_files",
                    .type = "boolean",
                    .description = "Default: true. Set false to list gitignored paths (build/, .zig-cache/, .git/, etc.).",
                },
            },
            .required = &.{"cwd"},
        },
        .system_prompt = list_directory_tool_system_prompt,
    },
};

// src/modules/agent/tools/list_directory_test.zig Tests for the list_directory agent tool: first-level directory listing (ls-like).

const builtin = @import("builtin");
const testing = std.testing;
const absPath = @import("test_path.zig").absPath;

const TestEnv = struct {
    tmp_dir: std.testing.TmpDir,
    root_abs: []const u8,

    fn deinit(self: *TestEnv, allocator: std.mem.Allocator) void {
        allocator.free(self.root_abs);
        self.tmp_dir.cleanup();
    }
};

fn setupRoot(allocator: std.mem.Allocator) !TestEnv {
    var tmp = std.testing.tmpDir(.{});
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &path_buf);
    return .{ .tmp_dir = tmp, .root_abs = try allocator.dupe(u8, path_buf[0..n]) };
}

// execute_list_directory — basic happy paths
