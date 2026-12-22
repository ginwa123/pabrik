const std = @import("std");
const posix = std.posix;
const schemas = @import("tool.zig");
const path_validate = @import("path_validate.zig");
const invalidPathReason = path_validate.invalidPathReason;
const text_normalize = @import("text_normalize.zig");
const normalizeLineEndings = text_normalize.normalizeLineEndings;
const helpers_image = @import("image.zig");
const BashInput = schemas.BashInput;
const ToolProperty = schemas.ToolProperty;
const ToolParameters = schemas.ToolParameters;
const AgentToolFunction = schemas.AgentToolFunction;
const AgentTool = schemas.AgentTool;

pub const ReadFileImage = struct {
    mime: []const u8,
    url: []u8,
    byte_len: usize,
};

pub const ReadFileResult = struct {
    content: []u8,
    total_lines: usize,
    start_line: usize,
    end_line: usize,
    image: ?ReadFileImage = null,

    pub fn deinit(self: ReadFileResult, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
        if (self.image) |img| allocator.free(img.url);
    }
};

pub const ReadFileOptions = struct {
    offset: ?usize = null, // line number to start from (0-indexed)
    limit: ?usize = null, // max number of lines to return
};

pub fn readFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    opts: ReadFileOptions,
) !ReadFileResult {
    // The LLM chooses this path.
    if (invalidPathReason(path)) |reason| {
        std.log.debug("read_file rejected path: {s}", .{reason});
        return error.InvalidPathReason;
    }

    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer std.Io.File.close(file, io);

    // A head peek decides whether the whole file is worth reading: an image is refused from its reported size, so a 500 MB "screenshot.png" costs one pread and one …
    const is_image = blk: {
        var head: [helpers_image.header_len]u8 = undefined;
        const len = file.readPositionalAll(io, &head, 0) catch 0;
        break :blk helpers_image.sniffImageMime(head[0..len]) != null;
    };
    if (is_image) {
        const stat = try file.stat(io);
        if (stat.size > helpers_image.max_inline_bytes) return error.ImageTooLarge;
    }

    const on_disk = if (is_image)
        // The stat above can race a writer, so the read keeps the same ceiling.
        std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(helpers_image.max_inline_bytes + 1)) catch |err| switch (err) {
            error.FileTooBig => return error.ImageTooLarge,
            else => return err,
        }
    else
        try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(std.math.maxInt(usize)));
    defer allocator.free(on_disk);

    return shapeContent(allocator, on_disk, opts);
}

/// The file's bytes, shaped into the paginated result.
pub fn shapeContent(allocator: std.mem.Allocator, on_disk: []const u8, opts: ReadFileOptions) !ReadFileResult {
    // An image is answered with the image, not with its bytes as text: a screenshot handed to a model as mojibake costs context and says nothing.
    if (helpers_image.sniffImageMime(on_disk)) |mime| return shapeImage(allocator, on_disk, mime);
    if (helpers_image.looksBinary(on_disk)) return error.BinaryFileNotText;

    // Hand the model the LF form.
    const normalized = if (std.mem.indexOf(u8, on_disk, "\r\n") != null)
        try normalizeLineEndings(allocator, on_disk)
    else
        null;
    defer if (normalized) |n| allocator.free(n);
    const raw = normalized orelse on_disk;

    // count lines
    var total_lines: usize = 0;
    for (raw) |c| {
        if (c == '\n') total_lines += 1;
    }
    // handle no trailing newline
    if (raw.len > 0 and raw[raw.len - 1] != '\n') total_lines += 1;

    const offset = opts.offset orelse 0;
    const limit = opts.limit orelse total_lines;

    if (offset >= total_lines and total_lines > 0) {
        return error.OffsetOutOfRange;
    }

    // collect lines in [offset, offset+limit)
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var line_idx: usize = 0;
    var line_start: usize = 0;
    var captured: usize = 0;
    var end_line: usize = offset;

    for (raw, 0..) |c, i| {
        if (c == '\n' or i == raw.len - 1) {
            const line_end = if (c == '\n') i + 1 else i + 1;
            if (line_idx >= offset and captured < limit) {
                // Raw content only — no per-line number prefix.
                try out.appendSlice(allocator, raw[line_start..line_end]);
                captured += 1;
                end_line = line_idx;
            }
            line_idx += 1;
            line_start = line_end;
            if (captured >= limit) break;
        }
    }

    return ReadFileResult{
        .content = try out.toOwnedSlice(allocator),
        .total_lines = total_lines,
        .start_line = offset,
        .end_line = end_line,
    };
}

fn shapeImage(allocator: std.mem.Allocator, bytes: []const u8, mime: []const u8) !ReadFileResult {
    if (bytes.len > helpers_image.max_inline_bytes) return error.ImageTooLarge;
    return ReadFileResult{
        .content = try allocator.dupe(u8, ""),
        .total_lines = 0,
        .start_line = 0,
        .end_line = 0,
        .image = .{
            .mime = mime,
            .url = try helpers_image.toDataUrl(allocator, mime, bytes),
            .byte_len = bytes.len,
        },
    };
}

/// JSON payload for an image read.
pub const ReadFileImageJSON = struct {
    path: []const u8,
    mime: []const u8,
    bytes: usize,
    attached_as: []const u8,
};

pub fn toJSONImage(allocator: std.mem.Allocator, image: ReadFileImage, path: []const u8) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, ReadFileImageJSON{
        .path = path,
        .mime = image.mime,
        .bytes = image.byte_len,
        .attached_as = "image_url",
    }, .{});
}

/// JSON payload for a successful read: mirrors the old `<path>` /`<content>` / `<total_lines>` / `<start_line>` / `<end_line>` tags 1:1.
pub const ReadFileJSON = struct {
    path: []const u8,
    content: []const u8,
    total_lines: usize,
    start_line: usize,
    end_line: usize,
};

pub fn toJSONSuccess(allocator: std.mem.Allocator, result: ReadFileResult, path: []const u8) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, ReadFileJSON{
        .path = path,
        .content = result.content,
        .total_lines = result.total_lines,
        .start_line = result.start_line,
        .end_line = result.end_line,
    }, .{});
}

pub const read_file_tool_system_prompt =
    \\## Read File Tool — Behavior
    \\Use `read_file` to read file contents.
    \\- `cwd` is REQUIRED: the absolute directory this call works in. A relative `path` resolves against it; an absolute `path` is used as-is.
    \\- For large files, use `offset` + `limit` to paginate (500 lines per page). Check `total_lines` first.
    \\- Content is raw (no per-line number prefixes). Derive absolute 1-indexed line numbers as `start_line + 1 + index`.
    \\- Never guess offsets — read sequentially.
    \\- An image (png/jpeg/gif/webp) is attached to you as a picture you can see; the text is `{path,mime,bytes,attached_as}` and offset/limit do not apply. Look at the picture before describing what it shows.
    \\- Any other binary is refused with `BinaryFileNotText` — do not retry it as text.
    \\
;

pub const read_file_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "read_file",
        .description =
        \\Read a file by path. Returns content, total_lines, start_line, end_line.
        \\
        \\Omit offset/limit to read the whole file; paginate large files with offset + limit (recommended page: 500 lines), checking total_lines from a prior call first — never guess offsets. Content is raw, with no line-number prefixes: absolute 1-indexed line numbers are start_line + 1 + index.
        \\
        \\An IMAGE (png/jpeg/gif/webp) is attached to you as a picture you can see; the text payload is {path,mime,bytes,attached_as} and offset/limit do not apply. Any other binary file is refused with BinaryFileNotText instead of being returned as garbled text.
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
                    .name = "offset",
                    .type = "number",
                    .description = "Line to start from (0-indexed). Default: 0.",
                },
                .{
                    .name = "limit",
                    .type = "number",
                    .description = "Max lines to return. Default: entire file.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute directory this call works in; a relative `path` resolves against it. Pass the tree you are editing (your worktree root, NOT the server's directory).",
                },
            },
            .required = &.{ "path", "cwd" },
        },
        .system_prompt = read_file_tool_system_prompt,
    },
};

// ─── Raw-content contract tests ─────────────────────────────────────────
