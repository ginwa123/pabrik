const std = @import("std");
const schemas = @import("schemas.zig");
const path_validate = @import("helpers").path_validate;
const helpers_image = @import("helpers").image;

const AgentTool = schemas.AgentTool;

/// The largest image this tool will read (5 MB). Anything bigger is refused
/// before it is decoded or sent.
pub const max_image_bytes: usize = 5 * 1024 * 1024;

pub const ReadImageInput = struct {
    path: []const u8,
    /// REQUIRED on the wire.
    cwd: []const u8 = "",
};

/// A validated image, ready to be carried to the model.
pub const ReadImageResult = struct {
    mime: []const u8,
    /// The bytes to send: the input slice, or `resized` when it was downscaled.
    bytes: []const u8,
    /// Owned by the result when the image was downscaled.
    resized: ?[]u8 = null,
    dimensions: ?helpers_image.Dimensions = null,

    pub fn deinit(self: *ReadImageResult, allocator: std.mem.Allocator) void {
        if (self.resized) |r| allocator.free(r);
    }
};

/// Validate + shape image bytes: supported format, under the size cap, and no
/// longer than the vision limit on its longest side.
pub fn shapeImage(allocator: std.mem.Allocator, input: []const u8) !ReadImageResult {
    if (input.len > max_image_bytes) return error.ImageTooLarge;
    const mime = helpers_image.sniffImageMime(input) orelse return error.NotAnImage;

    var result = ReadImageResult{
        .mime = mime,
        .bytes = input,
        .dimensions = helpers_image.dimensions(input),
    };
    errdefer result.deinit(allocator);

    if (result.dimensions) |d| {
        if (@max(d.width, d.height) > helpers_image.max_vision_side) {
            // Only PNG can be decoded + re-encoded with what std ships; a
            // JPEG/WebP/GIF that big is refused with an actionable message
            // rather than sent oversized or silently truncated.
            if (!std.mem.eql(u8, mime, "image/png")) return error.ImageOverVisionLimit;
            const small = try helpers_image.resizePng(allocator, input, helpers_image.max_vision_side);
            result.resized = small;
            result.bytes = small;
            result.dimensions = helpers_image.dimensions(small);
        }
    }
    return result;
}

pub const read_image_tool_system_prompt =
    \\## Read Image Tool — Behavior
    \\Use `read_image` to look at a local image (png/jpeg/gif/webp).
    \\- `cwd` is REQUIRED: the absolute directory this call works in. A relative `path` resolves against it.
    \\- The picture is attached to you as an image you can see; the text payload is `{path,media_type,bytes,width,height,attached_as}`.
    \\- Files over 5 MB are refused. An image whose longest side is over 1568 px is downscaled before it is sent (PNG in-process).
    \\- Look at the picture before describing what it shows.
    \\
;

pub const read_image_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "read_image",
        .description =
        \\Read a local image (png/jpeg/gif/webp) so you can SEE it. The picture is attached to you as an image; the text payload is {path,media_type,bytes,width,height,attached_as}.
        \\
        \\Files over 5 MB are refused. If the longest side is over 1568 px the image is downscaled first (PNG in-process; other formats must be converted to PNG or resized by the caller).
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "path",
                    .type = "string",
                    .description = "Path to the image. Absolute, or relative to `cwd`.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute directory this call works in; a relative `path` resolves against it. Pass the tree you are working in (your worktree root, NOT the server's directory).",
                },
            },
            .required = &.{ "path", "cwd" },
        },
        .system_prompt = read_image_tool_system_prompt,
    },
};

// ─── Exec adapter ─────────────────────────────────────────────────────────

const pabrikcore = @import("pabrikcore");
const tools = @import("../loop/tools.zig");
const ToolExecContext = tools.ToolExecContext;
const ToolExecResult = tools.ToolExecResult;
const agent = pabrikcore.agent;
const wrapToolOutput = tools.wrapToolOutput;
const error_explain = @import("tools_error_explain.zig");
const workspace_fs = @import("../loop/workspace_fs.zig");

pub fn execReadImage(ctx: ToolExecContext, tc: agent.ToolCall) !ToolExecResult {
    const parsed = std.json.parseFromSlice(
        ReadImageInput,
        ctx.allocator,
        tc.function.arguments,
        .{ .allocate = .alloc_always },
    ) catch |err| return failErr(ctx, tc, err, null);
    defer parsed.deinit();

    path_validate.validateCwd(parsed.value.cwd) catch |err| return failErr(ctx, tc, err, null);
    const path_abs = try path_validate.resolveAgainstCwd(ctx.allocator, parsed.value.cwd, parsed.value.path);
    defer ctx.allocator.free(path_abs);

    const input = readImageBytes(ctx, path_abs) catch |err| return failErr(ctx, tc, err, path_abs);
    defer ctx.allocator.free(input);

    var shaped = shapeImage(ctx.allocator, input) catch |err| return failErr(ctx, tc, err, path_abs);
    defer shaped.deinit(ctx.allocator);

    // The base64 payload is encoded prefix-less; only the data-URL carrier the
    // agent loop persists (and the providers require) adds `data:<mime>;base64,`.
    const b64 = try ctx.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(shaped.bytes.len));
    defer ctx.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, shaped.bytes);
    const data_url = try std.fmt.allocPrint(ctx.allocator, "data:{s};base64,{s}", .{ shaped.mime, b64 });
    errdefer ctx.allocator.free(data_url);

    // Size only: the base64 never reaches a log line.
    ctx.logger.debugFmt("[read_image] {s}: {d} bytes, {s}", .{ path_abs, shaped.bytes.len, shaped.mime });

    const inner = try std.json.Stringify.valueAlloc(ctx.allocator, .{
        .path = path_abs,
        .media_type = shaped.mime,
        .bytes = shaped.bytes.len,
        .width = if (shaped.dimensions) |d| d.width else @as(u32, 0),
        .height = if (shaped.dimensions) |d| d.height else @as(u32, 0),
        .attached_as = "image_url",
    }, .{});
    defer ctx.allocator.free(inner);

    const output = try wrapToolOutput(ctx.allocator, "read_image", tc.function.arguments, true, null, inner);
    return .{ .output = output, .output_allocated = true, .image_url = data_url };
}

/// Read the image through the session's workspace filesystem when it has one
/// (a guest workspace), else from the host, capped at `max_image_bytes`.
fn readImageBytes(ctx: ToolExecContext, path_abs: []const u8) ![]u8 {
    const guest = try workspace_fs.forSession(ctx.allocator, ctx.db, ctx.session_id);
    if (guest) |handle| {
        var fs = handle;
        defer fs.deinit();
        const bytes = try fs.readAll(path_abs);
        errdefer ctx.allocator.free(bytes);
        if (bytes.len > max_image_bytes) return error.ImageTooLarge;
        return bytes;
    }

    const file = try std.Io.Dir.cwd().openFile(ctx.io, path_abs, .{});
    defer std.Io.File.close(file, ctx.io);
    const stat = try file.stat(ctx.io);
    if (stat.size > max_image_bytes) return error.ImageTooLarge;
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path_abs, ctx.allocator, std.Io.Limit.limited(max_image_bytes + 1)) catch |err| switch (err) {
        error.FileTooBig => error.ImageTooLarge,
        else => err,
    };
}

fn failErr(ctx: ToolExecContext, tc: agent.ToolCall, err: anyerror, path_hint: ?[]const u8) !ToolExecResult {
    const err_msg = try error_explain.explain(ctx.allocator, err, path_hint);
    defer ctx.allocator.free(err_msg);
    return failMsg(ctx, tc, err_msg);
}

fn failMsg(ctx: ToolExecContext, tc: agent.ToolCall, msg: []const u8) !ToolExecResult {
    const output = try wrapToolOutput(ctx.allocator, "read_image", tc.function.arguments, false, msg, "");
    return .{ .output = output, .output_allocated = true };
}

// ─── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A valid 1x1 RGBA PNG.
const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0dIDATx\x9cc\xf8\xcf\xc0\xf0\x1f\x00\x05\x05\x02\x00\x9d\x9d\x3e\x1e\x00\x00\x00\x00IEND\xaeB`\x82";

test "shapeImage accepts a png under the caps and reports its size" {
    var shaped = try shapeImage(testing.allocator, tiny_png);
    defer shaped.deinit(testing.allocator);

    try testing.expectEqualStrings("image/png", shaped.mime);
    try testing.expectEqual(@as(usize, tiny_png.len), shaped.bytes.len);
    try testing.expect(shaped.resized == null);
    try testing.expectEqual(helpers_image.Dimensions{ .width = 1, .height = 1 }, shaped.dimensions.?);
}

test "shapeImage refuses a file that is not an image" {
    try testing.expectError(error.NotAnImage, shapeImage(testing.allocator, "plain text, no magic bytes"));
}

test "shapeImage refuses an image past 5 MB before doing any work" {
    const big = try testing.allocator.alloc(u8, max_image_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 0);
    @memcpy(big[0..tiny_png.len], tiny_png);

    try testing.expectError(error.ImageTooLarge, shapeImage(testing.allocator, big));
}

test "shapeImage refuses an oversized non-png instead of sending it unshrunk" {
    // A WebP header that reports 2000x100: past the vision limit and not PNG.
    const webp = "RIFF\x00\x00\x00\x00WEBPVP8X\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\xCF\x07\x00" ++ "\x63\x00\x00";
    try testing.expectError(error.ImageOverVisionLimit, shapeImage(testing.allocator, webp));
}

test "the tool schema requires path and cwd" {
    const required = read_image_tool.function.parameters.required;
    try testing.expectEqual(@as(usize, 2), required.len);
    try testing.expectEqualStrings("path", required[0]);
    try testing.expectEqualStrings("cwd", required[1]);
}
