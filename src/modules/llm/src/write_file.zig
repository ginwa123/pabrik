const std = @import("std");
const schemas = @import("tool.zig");
const path_validate = @import("path_validate.zig");
const invalidPathReason = path_validate.invalidPathReason;
const ToolProperty = schemas.ToolProperty;
const ToolParameters = schemas.ToolParameters;
const AgentToolFunction = schemas.AgentToolFunction;
const AgentTool = schemas.AgentTool;

pub const WriteFileInput = struct {
    path: []const u8,
    content: []const u8,
    create_with_dir: bool = false,
    /// REQUIRED on the wire.
    cwd: []const u8 = "",
};

pub const WriteFileResult = struct {
    path: []const u8,

    pub fn deinit(self: WriteFileResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Parent directory to create for `path`, or null when there is nothing to create.
pub fn parentDirToCreate(path: []const u8) ?[]const u8 {
    return std.fs.path.dirname(path);
}

/// Create `dir_path`, unless it is already there.
fn ensureDir(io: std.Io, dir_path: []const u8) !void {
    if (std.Io.Dir.cwd().access(io, dir_path, .{})) |_| {
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
}

pub fn writeFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: WriteFileInput,
) !WriteFileResult {
    const path = input.path;
    // See helpers/path_validate.zig — a malformed NT name panics the process rather than failing this call.
    if (invalidPathReason(path)) |reason| {
        std.log.debug("write_file rejected path: {s}", .{reason});
        return error.InvalidPathReason;
    }

    // If create_with_dir is true, proactively create parent directories with makePath
    if (input.create_with_dir) {
        if (parentDirToCreate(path)) |dir_path| {
            try ensureDir(io, dir_path);
        }
    }

    const file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            const path_copy = try allocator.dupe(u8, path);
            defer allocator.free(path_copy);

            if (parentDirToCreate(path_copy)) |dir_path| {
                try ensureDir(io, dir_path);
                const file = try std.Io.Dir.cwd().createFile(io, path, .{});
                defer std.Io.File.close(file, io);

                try std.Io.File.writeStreamingAll(file, io, input.content);
                return WriteFileResult{
                    .path = try allocator.dupe(u8, path),
                };
            }
        }
        return err;
    };
    defer std.Io.File.close(file, io);

    try std.Io.File.writeStreamingAll(file, io, input.content);
    return WriteFileResult{
        .path = try allocator.dupe(u8, path),
    };
}

/// JSON payload for a write result: mirrors the old `<file_write>` tag 1:1.
pub const WriteFileJSON = struct {
    file_write: []const u8,
    @"error": ?[]const u8 = null,
};

pub fn toJSONSuccess(allocator: std.mem.Allocator, result: WriteFileResult) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, WriteFileJSON{
        .file_write = result.path,
    }, .{});
}

pub fn toJSONError(allocator: std.mem.Allocator, err: anyerror, path: []const u8) ![]u8 {
    const message: []const u8 = switch (err) {
        error.PathNotFound => try std.fmt.allocPrint(allocator, "Directory for path '{s}' not found. Check if the parent directory exists.", .{path}),
        error.InputOutput => try std.fmt.allocPrint(allocator, "Failed to write file '{s}'. Check write permissions.", .{path}),
        error.FileTooBig => try std.fmt.allocPrint(allocator, "File '{s}' is larger than one write request can carry. Write it in pieces.", .{path}),
        else => try std.fmt.allocPrint(allocator, "Unexpected error: {s}", .{@errorName(err)}),
    };
    defer allocator.free(message);
    return try std.json.Stringify.valueAlloc(allocator, WriteFileJSON{
        .file_write = path,
        .@"error" = message,
    }, .{});
}

pub const write_file_tool_system_prompt =
    \\## Write File Tool — Behavior
    \\Use `write_file` to create or overwrite a file.
    \\- `cwd` is REQUIRED: the absolute directory this call works in. A relative `path` resolves against it; an absolute `path` is used as-is.
    \\- Provide `path` and full `content`. Set `create_with_dir=true` to auto-create parent directories.
    \\- For partial edits, prefer `text_replace` over rewriting the whole file.
    \\
;

pub const write_file_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "write_file",
        .description =
        \\Write content to a new file: creates it if absent, overwrites if present. Set `create_with_dir` to create missing parent directories. For partial updates use `text_replace` instead. Returns `{"file_write": <path>, "error": null}`.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "path",
                    .type = "string",
                    .description = "Path to the file. Absolute, or relative to `cwd`.",
                },
                .{
                    .name = "content",
                    .type = "string",
                    .description = "Content to write.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute directory this call works in; a relative `path` resolves against it. Pass the tree you are editing (your worktree root, NOT the server's directory).",
                },

                .{
                    .name = "create_with_dir",
                    .type = "boolean",
                    .description = "If true, create missing parent directories. Default: false.",
                },
            },
            .required = &.{ "path", "content", "cwd" },
        },
        .system_prompt = write_file_tool_system_prompt,
    },
};

const testing = std.testing;
const absPath = @import("test_path.zig").absPath;

// Test helpers

fn deleteFile(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
}

fn deleteDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteDir(testing.io, path) catch {};
}

// Best-effort cleanup for a test's full directory tree.
fn deleteTestTree(parents_deep_first: []const []const u8, leaf_file: []const u8) void {
    deleteFile(leaf_file);
    for (parents_deep_first) |dir| {
        deleteDir(dir);
    }
}

/// Read back a file's full contents into a freshly allocated slice.
fn readFileContents(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(4 << 20));
}

/// Return the on-disk size of a file (0 if missing).
fn fileSize(path: []const u8) u64 {
    var f = std.Io.Dir.cwd().openFile(testing.io, path, .{}) catch return 0;
    defer f.close(testing.io);
    return std.Io.File.length(f, testing.io) catch 0;
}

// Section 1: Happy path (sanity baseline)
