const std = @import("std");
const repeat = @import("repeat.zig");
const schemas = @import("tool.zig");
const path_validate = @import("path_validate.zig");
const invalidPathReason = path_validate.invalidPathReason;
const ToolProperty = schemas.ToolProperty;
const ToolParameters = schemas.ToolParameters;
const AgentToolFunction = schemas.AgentToolFunction;
const AgentTool = schemas.AgentTool;

pub const TextReplaceInput = struct {
    path: []const u8,
    old_str: []const u8,
    new_str: []const u8,
    /// REQUIRED on the wire.
    cwd: []const u8 = "",
};

pub const TextReplaceError = error{
    InvalidPath,
    OldStrNotFound,
    OldStrNotUnique,
    PathNotFound,
    WriteFailed,
};

// Diagnostic info returned alongside errors to help users fix issues
pub const TextReplaceDiagnostic = struct {
    // How many lines differed
    line_count: usize,
    // Number of trailing spaces difference (if whitespace mismatch)
    trailing_space_diff: ?usize = null,
    // True if file had CRLF and input used LF
    had_crlf: bool = false,
};

// Batch Text Replace Types

/// Result of text replace operation with diff view
pub const TextReplaceResult = struct {
    ok: void,
    /// Diff view showing before/after changes
    diff_view: ?DiffView = null,

    pub fn deinit(self: *TextReplaceResult, allocator: std.mem.Allocator) void {
        if (self.diff_view) |*dv| {
            dv.deinit(allocator);
        }
    }
};

/// Diff view showing before and after content (git-style split view)
pub const DiffView = struct {
    /// Unified diff format showing the change with +/-/space prefixes
    unified: []const u8,
    /// Content before the change (for split view)
    before: []const u8,
    /// Content after the change (for split view)
    after: []const u8,
    /// Number of lines changed (added + removed)
    lines_changed: usize,

    pub fn deinit(self: *DiffView, allocator: std.mem.Allocator) void {
        allocator.free(self.unified);
        allocator.free(self.before);
        allocator.free(self.after);
    }
};

/// Normalize CRLF (\r\n) to LF (\n), always returns a new allocation
pub fn normalizeLineEndings(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, content, "\r\n") == null) {
        // No CRLF found — still allocate so caller always owns the result
        return try allocator.dupe(u8, content);
    }

    // CRLF found — allocate new buffer and filter
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    while (i < content.len) {
        if (i < content.len - 1 and content[i] == '\r' and content[i + 1] == '\n') {
            // Convert CRLF to LF
            try result.append(allocator, '\n');
            i += 2;
        } else {
            try result.append(allocator, content[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// Strip trailing whitespace from each line, returns new allocation if needed
fn stripTrailingWhitespace(allocator: std.mem.Allocator, content: []const u8, had_crlf: bool) ![]const u8 {
    const newline_char: u8 = if (had_crlf) '\r' else '\n';
    const newline: []const u8 = if (had_crlf) "\r\n" else "\n";

    // Check if any line has trailing whitespace
    var has_trailing = false;
    var line_start: usize = 0;
    for (content, 0..) |byte, idx| {
        if (byte == newline_char or (had_crlf and byte == '\n' and idx > 0 and content[idx - 1] == '\r')) {
            // Check line before this newline
            var line_end = idx;
            if (had_crlf and byte == '\n' and idx > 0 and content[idx - 1] == '\r') {
                line_end = idx - 1; // Don't include \r in line
            }
            while (line_end > line_start and (content[line_end - 1] == ' ' or content[line_end - 1] == '\t')) {
                line_end -= 1;
            }
            if (line_end < idx) {
                has_trailing = true;
            }
            line_start = idx + 1;
            if (had_crlf and byte == '\n') {
                line_start += 1;
            }
        }
    }

    if (!has_trailing) {
        return content; // No trailing whitespace found
    }

    // Build new content without trailing whitespace
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    line_start = 0;
    for (content, 0..) |byte, idx| {
        if (byte == newline_char or (had_crlf and byte == '\n' and idx > 0 and content[idx - 1] == '\r')) {
            // Copy line (up to first trailing whitespace)
            var line_end = idx;
            if (had_crlf and byte == '\n' and idx > 0 and content[idx - 1] == '\r') {
                try result.appendSlice(allocator, content[line_start..line_end]);
                try result.appendSlice(allocator, newline);
                line_start = idx + 1;
                continue;
            }
            while (line_end > line_start and (content[line_end - 1] == ' ' or content[line_end - 1] == '\t')) {
                line_end -= 1;
            }
            try result.appendSlice(allocator, content[line_start..line_end]);
            try result.appendSlice(allocator, newline);
            line_start = idx + 1;
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// Convert LF to CRLF
pub fn lfToCrlf(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, content, "\n") == null) {
        return try allocator.dupe(u8, content);
    }

    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    for (content) |byte| {
        if (byte == '\n') {
            try result.append(allocator, '\r');
        }
        try result.append(allocator, byte);
    }

    return try result.toOwnedSlice(allocator);
}

/// Generate unified diff format showing the change with git merge conflict style Output includes both traditional unified diff AND split view with conflict …
pub fn generateUnifiedDiff(
    allocator: std.mem.Allocator,
    raw: []const u8,
    first: usize,
    old_str: []const u8,
    new_str: []const u8,
) !struct { unified: []const u8, lines_changed: usize } {
    // Split into lines
    var old_lines = std.ArrayList([]const u8).empty;
    defer old_lines.deinit(allocator);
    var new_lines = std.ArrayList([]const u8).empty;
    defer new_lines.deinit(allocator);

    var start: usize = 0;
    var i: usize = 0;
    while (i <= raw.len) : (i += 1) {
        const is_end = i == raw.len;
        const is_newline = i < raw.len and raw[i] == '\n';
        if (is_end or is_newline) {
            const end = if (is_newline) i else raw.len;
            const line = raw[start..end];
            try old_lines.append(allocator, line);
            try new_lines.append(allocator, line);
            start = i + 1;
        }
    }

    // Find which line the replacement starts on
    var line_idx: usize = 0;
    var char_count: usize = 0;
    while (line_idx < old_lines.items.len) {
        const line = old_lines.items[line_idx];
        if (char_count + line.len + 1 > first) break;
        char_count += line.len + 1; // +1 for newline
        line_idx += 1;
    }

    var old_str_line_list = std.ArrayList([]const u8).empty;
    defer old_str_line_list.deinit(allocator);
    start = 0;
    i = 0;
    while (i <= old_str.len) : (i += 1) {
        const is_end = i == old_str.len;
        const is_newline = i < old_str.len and old_str[i] == '\n';
        if (is_end or is_newline) {
            const end = if (is_newline) i else old_str.len;
            try old_str_line_list.append(allocator, old_str[start..end]);
            start = i + 1;
        }
    }

    // Split new_str into its lines
    var new_str_line_list = std.ArrayList([]const u8).empty;
    defer new_str_line_list.deinit(allocator);
    start = 0;
    i = 0;
    while (i <= new_str.len) : (i += 1) {
        const is_end = i == new_str.len;
        const is_newline = i < new_str.len and new_str[i] == '\n';
        if (is_end or is_newline) {
            const end = if (is_newline) i else new_str.len;
            try new_str_line_list.append(allocator, new_str[start..end]);
            start = i + 1;
        }
    }

    // Build unified diff output
    var diff = std.ArrayList(u8).empty;
    defer diff.deinit(allocator);

    // Determine context lines (3 before/after)
    const context_start: usize = if (line_idx >= 3) line_idx - 3 else 0;
    const old_end_line = line_idx + old_str_line_list.items.len;
    const new_end_line = line_idx + new_str_line_list.items.len;
    const context_end: usize = @min(old_lines.items.len, @max(old_end_line, new_end_line) + 3);

    // Write traditional unified diff header
    try diff.appendSlice(allocator, "--- a/(file)\n");
    try diff.appendSlice(allocator, "+++ b/(file)\n");

    // Write hunk header: @@ -start,count +start,count @@
    const old_count = context_end - context_start;
    const line_diff = if (new_str_line_list.items.len >= old_str_line_list.items.len)
        new_str_line_list.items.len - old_str_line_list.items.len
    else
        old_str_line_list.items.len - new_str_line_list.items.len;
    const new_count = context_end - context_start + line_diff;

    var hunk_buf: [64]u8 = undefined;
    const hunk = try std.fmt.bufPrint(&hunk_buf, "@@ -{d},{d} +{d},{d} @@\n", .{
        context_start + 1,
        old_count,
        context_start + 1,
        new_count,
    });
    try diff.appendSlice(allocator, hunk);

    // Write context + change lines
    var out_line_idx: usize = context_start;
    while (out_line_idx < context_end) : (out_line_idx += 1) {
        const is_in_old_range = out_line_idx >= line_idx and out_line_idx < old_end_line;
        const is_in_new_range = out_line_idx >= line_idx and out_line_idx < new_end_line;

        if (is_in_old_range and !is_in_new_range) {
            // Line removed
            try diff.append(allocator, '-');
            try diff.appendSlice(allocator, old_str_line_list.items[out_line_idx - line_idx]);
            try diff.append(allocator, '\n');
        } else if (!is_in_old_range and is_in_new_range) {
            // Line added
            try diff.append(allocator, '+');
            try diff.appendSlice(allocator, new_str_line_list.items[out_line_idx - line_idx]);
            try diff.append(allocator, '\n');
        } else {
            // Context line
            try diff.append(allocator, ' ');
            try diff.appendSlice(allocator, old_lines.items[out_line_idx]);
            try diff.append(allocator, '\n');
        }
    }

    // Append separator between unified diff and split view
    try diff.appendSlice(allocator, "\n");

    // Write git merge conflict style split view
    try diff.appendSlice(allocator, "<<<<<<< BEFORE\n");
    for (old_str_line_list.items) |line| {
        try diff.appendSlice(allocator, line);
        try diff.append(allocator, '\n');
    }
    try diff.appendSlice(allocator, "=======\n");
    for (new_str_line_list.items) |line| {
        try diff.appendSlice(allocator, line);
        try diff.append(allocator, '\n');
    }
    try diff.appendSlice(allocator, ">>>>>>> AFTER\n");

    const unified = try diff.toOwnedSlice(allocator);
    const lines_changed = old_str_line_list.items.len + new_str_line_list.items.len;

    return .{ .unified = unified, .lines_changed = lines_changed };
}

/// Text replace - applies a single replacement in a file
pub fn executeTextReplace(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    old_str: []const u8,
    new_str: []const u8,
) !TextReplaceResult {
    if (std.mem.eql(u8, path, "")) {
        return TextReplaceError.PathNotFound;
    }
    // The LLM chooses this path.
    if (invalidPathReason(path)) |reason| {
        std.log.debug("text_replace rejected path: {s}", .{reason});
        return TextReplaceError.InvalidPath;
    }

    // Read existing file
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer std.Io.File.close(file, io);

    const on_disk = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(std.math.maxInt(usize)));
    defer allocator.free(on_disk);

    var applied = try applyTextReplace(allocator, on_disk, old_str, new_str);
    errdefer applied.deinit(allocator);

    // Write back to file
    const file_write = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer std.Io.File.close(file_write, io);
    std.Io.File.writeStreamingAll(file_write, io, applied.content) catch return error.WriteFailed;

    allocator.free(applied.content);
    return TextReplaceResult{ .ok = {}, .diff_view = applied.diff_view };
}

/// What a replace does to BYTES: the file after the change, and the diff that describes it.
pub const Applied = struct {
    content: []u8,
    diff_view: DiffView,

    pub fn deinit(self: Applied, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
        allocator.free(self.diff_view.unified);
        allocator.free(self.diff_view.before);
        allocator.free(self.diff_view.after);
    }
};

pub fn applyTextReplace(
    allocator: std.mem.Allocator,
    on_disk: []const u8,
    old_str: []const u8,
    new_str: []const u8,
) !Applied {
    // Detect and normalize line endings (CRLF -> LF)
    const had_crlf = std.mem.indexOf(u8, on_disk, "\r\n") != null;
    var normalized: ?[]u8 = null;
    defer if (normalized) |n| allocator.free(n);
    const raw = if (had_crlf) blk: {
        const converted = try normalizeLineEndings(allocator, on_disk);
        normalized = converted;
        break :blk converted;
    } else on_disk;

    // Find first occurrence
    const first = std.mem.indexOf(u8, raw, old_str) orelse {
        // Detailed diagnostic for "not found" — attempt to help user understand why
        _ = stripTrailingWhitespace(allocator, raw, had_crlf) catch raw;
        return TextReplaceError.OldStrNotFound;
    };

    // Check for a second occurrence — must be unique
    if (std.mem.indexOf(u8, raw[first + old_str.len ..], old_str) != null) {
        return TextReplaceError.OldStrNotUnique;
    }

    // Generate unified diff view showing the change
    const diff_result = try generateUnifiedDiff(allocator, raw, first, old_str, new_str);
    errdefer allocator.free(diff_result.unified);

    // Create diff view with before/after content showing ONLY the changed region (like git merge conflict: <<<<<<< BEFORE / ======= / >>>>>>> AFTER) before = just …
    const before_content = try allocator.dupe(u8, old_str);
    errdefer allocator.free(before_content);

    // Build after content for diff view: just new_str
    const after_content = try allocator.dupe(u8, new_str);
    errdefer allocator.free(after_content);

    // Create diff view
    const diff_view = DiffView{
        .unified = diff_result.unified,
        .before = before_content,
        .after = after_content,
        .lines_changed = diff_result.lines_changed,
    };

    // Build new content: before + new_str + after
    var content = std.ArrayList(u8).empty;
    errdefer content.deinit(allocator);

    try content.appendSlice(allocator, raw[0..first]);

    // If file had CRLF, decide whether to convert new_str: - If old_str ends with \n: old_str provides boundary \n, don't convert new_str - If old_str doesn't end …
    const old_str_ends_with_newline = old_str.len > 0 and old_str[old_str.len - 1] == '\n';
    const new_str_ends_with_newline = new_str.len > 0 and new_str[new_str.len - 1] == '\n';

    if (had_crlf and new_str_ends_with_newline and !old_str_ends_with_newline) {
        const new_str_crlf = try lfToCrlf(allocator, new_str);
        defer allocator.free(new_str_crlf);
        try content.appendSlice(allocator, new_str_crlf);
    } else {
        try content.appendSlice(allocator, new_str);
    }

    // Append suffix and normalize its trailing newline to CRLF if needed
    if (had_crlf) {
        const suffix = raw[first + old_str.len ..];
        if (suffix.len > 0 and suffix[suffix.len - 1] == '\n') {
            if (!old_str_ends_with_newline) {
                // old_str doesn't end with \n, so suffix's leading \n is the boundary Don't add extra \r here - the conversion below handles it
                for (suffix) |byte| {
                    if (byte == '\n') {
                        try content.append(allocator, '\r');
                    }
                    try content.append(allocator, byte);
                }
            } else {
                // old_str provides boundary \n, skip suffix's leading \r and its trailing \n
                const skip_leading_cr = suffix.len >= 2 and suffix[0] == '\r';
                const suffix_end_len: usize = if (skip_leading_cr) 2 else 1;
                try content.appendSlice(allocator, suffix[0 .. suffix.len - suffix_end_len]);
                try content.append(allocator, '\r');
                try content.append(allocator, '\n');
            }
        } else {
            try content.appendSlice(allocator, suffix);
        }
    } else {
        try content.appendSlice(allocator, raw[first + old_str.len ..]);
    }

    return .{ .content = try content.toOwnedSlice(allocator), .diff_view = diff_view };
}

/// JSON payloads mirror the old XML tags 1:1: `path` plus the `diff_view` children (`unified`, `before`, `after`, `lines_changed`).
pub const TextReplaceSuccessJSON = struct {
    path: []const u8,
    unified: ?[]const u8 = null,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
    lines_changed: ?usize = null,
    @"error": ?[]const u8 = null,
};

pub const TextReplaceErrorJSON = struct {
    path: []const u8,
    old_str: ?[]const u8 = null,
    new_str: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

/// The actionable message for an execution failure (not an arguments failure — the exec wrapper builds that one itself).
pub fn errorMessageFor(allocator: std.mem.Allocator, err: anyerror, path: []const u8) ![]u8 {
    return switch (err) {
        error.OldStrNotFound => try allocator.dupe(u8, "Make sure the text exists exactly once in the file."),
        error.OldStrNotUnique => try allocator.dupe(u8, "There are multiple occurrences of the text in the file. Expand old_str to include more context to make it unique."),
        error.PathNotFound => try std.fmt.allocPrint(allocator, "File '{s}' not found. Check if the path is correct.", .{path}),
        error.WriteFailed => try std.fmt.allocPrint(allocator, "Failed to write to file '{s}'.", .{path}),
        else => try std.fmt.allocPrint(allocator, "Unexpected error: {s}", .{@errorName(err)}),
    };
}

pub fn toJSONSuccess(allocator: std.mem.Allocator, result: TextReplaceResult, path: []const u8) ![]u8 {
    const dv = result.diff_view;
    return try std.json.Stringify.valueAlloc(allocator, TextReplaceSuccessJSON{
        .path = path,
        .unified = if (dv) |d| d.unified else null,
        .before = if (dv) |d| d.before else null,
        .after = if (dv) |d| d.after else null,
        .lines_changed = if (dv) |d| d.lines_changed else null,
    }, .{});
}

pub fn toJSONError(allocator: std.mem.Allocator, err: anyerror, path: []const u8, old_str: []const u8) ![]u8 {
    const message = try errorMessageFor(allocator, err, path);
    defer allocator.free(message);
    return try std.json.Stringify.valueAlloc(allocator, TextReplaceErrorJSON{
        .path = path,
        .old_str = old_str,
        .@"error" = message,
    }, .{});
}

/// Detailed error payload carrying the original args (replaces `xmlError`).
pub fn toJSONErrorDetailed(allocator: std.mem.Allocator, err_msg: []const u8, path: []const u8, old_str: []const u8, new_str: []const u8) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, TextReplaceErrorJSON{
        .path = path,
        .old_str = old_str,
        .new_str = new_str,
        .@"error" = err_msg,
    }, .{});
}

/// Properties for text_replace tool
pub const text_replace_tool_system_prompt =
    \\## Text Replace Tool — Behavior
    \\Use `text_replace` for surgical single-occurrence edits.
    \\- `cwd` is REQUIRED: the absolute directory this call works in. A relative `path` resolves against it; an absolute `path` is used as-is.
    \\- Read the file first to confirm the exact `old_str` (must match exactly once).
    \\- Provide `new_str` as the replacement; empty string deletes.
    \\- For multi-line changes, ensure context is unique.
    \\
;

pub const text_replace_tool: AgentTool = .{
    .type = "function",
    .function = .{
        .name = "text_replace",
        .description =
        \\Replace a string in a file. old_str must match exactly once;
        \\expand context if ambiguous. new_str can be empty to delete.
        \\`cwd` is REQUIRED and must be an absolute path: it is the directory this call works in, and a relative `path` resolves against it.
        \\Read the file first to confirm current content.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{ .name = "path", .type = "string", .description = "Path to the file. Absolute, or relative to `cwd`." },
                .{ .name = "old_str", .type = "string", .description = "Exact text to replace (must appear exactly once)." },
                .{ .name = "new_str", .type = "string", .description = "Replacement text, or empty string to delete." },
                .{ .name = "cwd", .type = "string", .description = "REQUIRED. Absolute path to the directory this call works in. A relative `path` resolves against it; an absolute `path` is used as-is. Pass the tree you are actually editing (your worktree root, NOT the server's directory)." },
            },
            .required = &.{ "path", "old_str", "new_str", "cwd" },
        },
    },
};

const absPath = @import("test_path.zig").absPath;

fn createTestFile(path: []const u8, content: []const u8) !void {
    // Ensure parent directory exists using createDirPath
    if (std.fs.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
    }
    // Write content to file using same pattern as write_file.zig
    const file = std.Io.Dir.cwd().createFile(std.testing.io, path, .{}) catch |file_err| {
        if (file_err == error.FileNotFound) {
            const dir = std.fs.path.dirname(path) orelse ".";
            try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
            const new_file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
            defer std.Io.File.close(new_file, std.testing.io);
            try std.Io.File.writeStreamingAll(new_file, std.testing.io, content);
            return;
        }
        return file_err;
    };
    defer std.Io.File.close(file, std.testing.io);
    try std.Io.File.writeStreamingAll(file, std.testing.io, content);
}

fn deleteTestFile(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
}
