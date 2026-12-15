const std = @import("std");

/// The raster formats every chat provider accepts as an `image_url` part.
pub fn sniffImageMime(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xFF\xD8\xFF")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return "image/gif";
    if (bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// A NUL byte in the head of a file is what makes it unreadable as text.
pub fn looksBinary(bytes: []const u8) bool {
    const head = bytes[0..@min(bytes.len, 8192)];
    return std.mem.indexOfScalar(u8, head, 0) != null;
}

/// How many leading bytes the magic-byte sniff needs.
pub const header_len: usize = 512;

/// The largest image `read_file` will inline, taken from the lowest real limit
pub const max_inline_bytes: usize = 4 * 1024 * 1024;

/// `data:<mime>;base64,<payload>` — the only shape the providers accept and the only shape `validateImageUrls` lets through.
pub fn toDataUrl(allocator: std.mem.Allocator, mime: []const u8, bytes: []const u8) ![]u8 {
    const prefix_len = "data:".len + mime.len + ";base64,".len;
    const url = try allocator.alloc(u8, prefix_len + std.base64.standard.Encoder.calcSize(bytes.len));
    errdefer allocator.free(url);
    @memcpy(url[0..5], "data:");
    @memcpy(url[5 .. 5 + mime.len], mime);
    @memcpy(url[5 + mime.len .. prefix_len], ";base64,");
    _ = std.base64.standard.Encoder.encode(url[prefix_len..], bytes);
    return url;
}

/// Extract all base64 image URLs from a message Looks for patterns like: data:image/png;base64,... or data:image/jpeg;base64,...
pub fn extractBase64ImageUrls(message: []const u8, allocator: std.mem.Allocator) ![][]const u8 {
    const prefix = "data:image/";
    const base64_marker = ";base64,";

    var results = std.ArrayList([]const u8).empty;
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    var search_start: usize = 0;

    while (true) {
        // Find the next prefix starting from search_start
        const prefix_idx = std.mem.indexOf(u8, message[search_start..], prefix) orelse break;
        const data_start = search_start + prefix_idx;

        // Find the base64 marker after the prefix
        const base64_idx = std.mem.indexOf(u8, message[data_start..], base64_marker) orelse break;
        const marker_start = data_start + base64_idx;

        // Find the end of the data URL
        const data_start_pos = marker_start + base64_marker.len;
        const remaining = message[data_start_pos..];

        // Find end of base64 data Valid base64 chars: A-Z, a-z, 0-9, +, /, = Stop when we hit whitespace, punctuation, OR another data:image/ pattern
        var end_idx: usize = remaining.len;
        for (remaining, 0..) |byte, i| {
            // Check if byte is a valid base64 character Valid: A-Z (65-90), a-z (97-122), 0-9 (48-57), + (43), / (47), = (61)
            const is_base64_char = (byte >= 'A' and byte <= 'Z') or
                (byte >= 'a' and byte <= 'z') or
                (byte >= '0' and byte <= '9') or
                byte == '+' or byte == '/' or byte == '=';

            // Stop at whitespace (space, tab, newline, carriage return)
            if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
                end_idx = i;
                break;
            }

            // Stop if byte is not a valid base64 character (could be punctuation or control char)
            if (!is_base64_char) {
                end_idx = i;
                break;
            }

            // Stop at common punctuation that terminates URLs
            if (byte == '.' or byte == ',' or byte == '"' or byte == '\'' or
                byte == ')' or byte == ']' or byte == '}' or byte == '>' or
                byte == ':' or byte == ';')
            {
                end_idx = i;
                break;
            }
            // Stop if next chars start another image pattern
            if (i + prefix.len <= remaining.len) {
                const possible_prefix = remaining[i..];
                if (std.mem.startsWith(u8, possible_prefix, prefix)) {
                    end_idx = i;
                    break;
                }
            }
        }

        // Extract the full data URL and store a copy
        const full_url = message[data_start .. data_start_pos + end_idx];
        const url_copy = try allocator.dupe(u8, full_url);
        errdefer allocator.free(url_copy);

        try results.append(allocator, url_copy);

        // Move search position past this image for next iteration
        search_start = data_start_pos + end_idx;
    }

    return try results.toOwnedSlice(allocator);
}

// ─── Vision limits, header dimensions, data: URLs and PNG downscaling ─────

/// The longest side a vision model keeps at full fidelity; anything larger is
/// downscaled before it is sent.
pub const max_vision_side: u32 = 1568;

pub const Dimensions = struct {
    width: u32,
    height: u32,
};

/// Pixel dimensions from a format's header alone (no decode): png, jpeg, gif, webp.
pub fn dimensions(bytes: []const u8) ?Dimensions {
    if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) {
        return .{
            .width = std.mem.readVarInt(u32, bytes[16..20], .big),
            .height = std.mem.readVarInt(u32, bytes[20..24], .big),
        };
    }
    if (bytes.len >= 4 and std.mem.startsWith(u8, bytes, "\xFF\xD8")) return jpegDimensions(bytes);
    if (bytes.len >= 10 and std.mem.startsWith(u8, bytes, "GIF8")) {
        return .{
            .width = std.mem.readVarInt(u16, bytes[6..8], .little),
            .height = std.mem.readVarInt(u16, bytes[8..10], .little),
        };
    }
    if (bytes.len >= 30 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        return webpDimensions(bytes);
    }
    return null;
}

/// Walk the JPEG marker segments to the first SOF (its height/width are all a
/// vision caller needs, and it lets a huge file be refused before any decode).
fn jpegDimensions(bytes: []const u8) ?Dimensions {
    var i: usize = 2;
    while (i + 4 <= bytes.len) {
        if (bytes[i] != 0xFF) {
            i += 1;
            continue;
        }
        const marker = bytes[i + 1];
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        i += 2;
        // Standalone markers carry no length.
        if (marker == 0xD8 or marker == 0xD9 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (i + 2 > bytes.len) return null;
        const len = std.mem.readVarInt(u16, bytes[i..][0..2], .big);
        if (len < 2) return null;
        // SOF0..SOF15, except DHT (C4), JPG (C8) and DAC (CC).
        const is_sof = marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC;
        if (is_sof) {
            if (i + 7 > bytes.len) return null;
            return .{
                .height = std.mem.readVarInt(u16, bytes[i + 3 ..][0..2], .big),
                .width = std.mem.readVarInt(u16, bytes[i + 5 ..][0..2], .big),
            };
        }
        i += len;
    }
    return null;
}

fn webpDimensions(bytes: []const u8) ?Dimensions {
    const tag = bytes[12..16];
    if (std.mem.eql(u8, tag, "VP8X")) {
        return .{
            .width = 1 + (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16)),
            .height = 1 + (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16)),
        };
    }
    if (std.mem.eql(u8, tag, "VP8 ")) {
        // The lossy keyframe header: start code, then 14-bit width/height.
        if (!(bytes[23] == 0x9D and bytes[24] == 0x01 and bytes[25] == 0x2A)) return null;
        return .{
            .width = std.mem.readVarInt(u16, bytes[26..28], .little) & 0x3FFF,
            .height = std.mem.readVarInt(u16, bytes[28..30], .little) & 0x3FFF,
        };
    }
    if (std.mem.eql(u8, tag, "VP8L")) {
        // Lossless: signature 0x2F, then 14-bit (width-1) and 14-bit (height-1).
        if (bytes[20] != 0x2F) return null;
        const bits = std.mem.readVarInt(u32, bytes[21..25], .little);
        return .{
            .width = (bits & 0x3FFF) + 1,
            .height = ((bits >> 14) & 0x3FFF) + 1,
        };
    }
    return null;
}

pub const DataUrl = struct {
    mime: []const u8,
    /// The base64 payload with no `data:…;base64,` prefix.
    payload: []const u8,
};

/// Split `data:<mime>;base64,<payload>` into its mime and prefix-less payload.
pub fn splitDataUrl(url: []const u8) ?DataUrl {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const rest = url["data:".len..];
    const marker = std.mem.indexOf(u8, rest, ";base64,") orelse return null;
    const mime = rest[0..marker];
    if (mime.len == 0) return null;
    return .{ .mime = mime, .payload = rest[marker + ";base64,".len ..] };
}

/// Downscale a PNG so its longest side is at most `max_side`, re-encoding it.
/// Only 8-bit non-interlaced gray / rgb / gray+alpha / rgba is decoded; a shape
/// this cannot re-encode is refused instead of being sent broken.
pub fn resizePng(allocator: std.mem.Allocator, bytes: []const u8, max_side: u32) ![]u8 {
    if (bytes.len < 33 or !std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.InvalidPng;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;

    const width = std.mem.readVarInt(u32, bytes[16..20], .big);
    const height = std.mem.readVarInt(u32, bytes[20..24], .big);
    const bit_depth = bytes[24];
    const color_type = bytes[25];
    const interlace = bytes[28];
    if (width == 0 or height == 0) return error.InvalidPng;
    if (bit_depth != 8 or interlace != 0) return error.UnsupportedPng;
    const channels: usize = switch (color_type) {
        0 => 1, // gray
        2 => 3, // rgb
        4 => 2, // gray + alpha
        6 => 4, // rgba
        else => return error.UnsupportedPng,
    };
    if (@max(width, height) <= max_side) return allocator.dupe(u8, bytes);

    // Gather the IDAT payload: the pixel stream is the concatenation of them.
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var pos: usize = 8;
    while (pos + 12 <= bytes.len) {
        const len = std.mem.readVarInt(u32, bytes[pos..][0..4], .big);
        const typ = bytes[pos + 4 .. pos + 8];
        if (pos + 12 + len > bytes.len) return error.InvalidPng;
        if (std.mem.eql(u8, typ, "IDAT")) try idat.appendSlice(allocator, bytes[pos + 8 .. pos + 8 + len]);
        pos += 12 + len;
        if (std.mem.eql(u8, typ, "IEND")) break;
    }
    if (idat.items.len == 0) return error.InvalidPng;

    const stride = @as(usize, width) * channels;
    const expected = @as(usize, height) * (stride + 1);
    var input: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&input, .zlib, &window);
    const filtered = try decompress.reader.readAllocAll(allocator, expected);
    defer allocator.free(filtered);

    const pixels = try allocator.alloc(u8, stride * height);
    defer allocator.free(pixels);
    try unfilterPng(filtered, pixels, height, stride, channels);

    const longest = @max(width, height);
    const target_w: u32 = @max(1, @as(u32, @intCast(@as(u64, width) * max_side / longest)));
    const target_h: u32 = @max(1, @as(u32, @intCast(@as(u64, height) * max_side / longest)));
    const tw: usize = target_w;
    const th: usize = target_h;
    const out_stride = tw * channels;

    const out_pixels = try allocator.alloc(u8, out_stride * th);
    defer allocator.free(out_pixels);
    boxDownscale(pixels, width, height, channels, out_pixels, target_w, target_h);

    // One filter-0 scanline per row: the encoder re-filters from scratch.
    const raw = try allocator.alloc(u8, th * (out_stride + 1));
    defer allocator.free(raw);
    for (0..th) |y| {
        const row = y * (out_stride + 1);
        raw[row] = 0;
        @memcpy(raw[row + 1 .. row + 1 + out_stride], out_pixels[y * out_stride .. (y + 1) * out_stride]);
    }

    var aw = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    defer aw.deinit();
    var compress_window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&aw.writer, &compress_window, .zlib, .default);
    try compressor.writer.writeAll(raw);
    try compressor.finish();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], target_w, .big);
    std.mem.writeInt(u32, ihdr[4..8], target_h, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = color_type;
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendPngChunk(&out, allocator, "IHDR", &ihdr);
    try appendPngChunk(&out, allocator, "IDAT", aw.written());
    try appendPngChunk(&out, allocator, "IEND", "");
    return out.toOwnedSlice(allocator);
}

fn appendPngChunk(out: *std.ArrayList(u8), allocator: std.mem.Allocator, typ: []const u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len_buf);
    try out.appendSlice(allocator, typ);
    try out.appendSlice(allocator, data);
    var crc = std.hash.crc.@"CRC-32/ISO-HDLC".init();
    crc.update(typ);
    crc.update(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(allocator, &crc_buf);
}

/// Undo PNG's per-scanline filters (0 none, 1 sub, 2 up, 3 average, 4 paeth).
fn unfilterPng(filtered: []const u8, out: []u8, height: usize, stride: usize, bpp: usize) !void {
    var prev: []const u8 = &.{};
    for (0..height) |y| {
        const row = y * (stride + 1);
        if (row + 1 + stride > filtered.len) return error.InvalidPng;
        const filter = filtered[row];
        const src = filtered[row + 1 .. row + 1 + stride];
        const dst = out[y * stride .. (y + 1) * stride];
        switch (filter) {
            0 => @memcpy(dst, src),
            1 => for (dst, 0..) |*d, i| {
                d.* = src[i] +% (if (i >= bpp) dst[i - bpp] else 0);
            },
            2 => for (dst, 0..) |*d, i| {
                d.* = src[i] +% (if (y > 0) prev[i] else 0);
            },
            3 => for (dst, 0..) |*d, i| {
                const a: u16 = if (i >= bpp) dst[i - bpp] else 0;
                const b: u16 = if (y > 0) prev[i] else 0;
                d.* = src[i] +% @as(u8, @intCast((a + b) / 2));
            },
            4 => for (dst, 0..) |*d, i| {
                const a: i32 = if (i >= bpp) dst[i - bpp] else 0;
                const b: i32 = if (y > 0) prev[i] else 0;
                const c: i32 = if (i >= bpp and y > 0) prev[i - bpp] else 0;
                d.* = src[i] +% paeth(a, b, c);
            },
            else => return error.InvalidPngFilter,
        }
        prev = dst;
    }
}

fn paeth(a: i32, b: i32, c: i32) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return @intCast(a);
    if (pb <= pc) return @intCast(b);
    return @intCast(c);
}

/// Box-average downscale: every destination pixel is the mean of the source
/// rectangle it covers, which keeps a screenshot's text legible after shrinking.
fn boxDownscale(src: []const u8, sw: u32, sh: u32, channels: usize, dst: []u8, dw: u32, dh: u32) void {
    const w: usize = sw;
    const h: usize = sh;
    const tw: usize = dw;
    const th: usize = dh;
    for (0..th) |dy| {
        const y0 = dy * h / th;
        const y1 = @max(y0 + 1, (dy + 1) * h / th);
        for (0..tw) |dx| {
            const x0 = dx * w / tw;
            const x1 = @max(x0 + 1, (dx + 1) * w / tw);
            var sum: [4]u64 = .{ 0, 0, 0, 0 };
            var n: u64 = 0;
            for (y0..y1) |sy| {
                for (x0..x1) |sx| {
                    const off = (sy * w + sx) * channels;
                    for (0..channels) |k| sum[k] += src[off + k];
                    n += 1;
                }
            }
            const off = (dy * tw + dx) * channels;
            for (0..channels) |k| dst[off + k] = @intCast(sum[k] / n);
        }
    }
}

/// A complete PNG from raw 8-bit pixels (used by the resize tests).
fn encodePng(allocator: std.mem.Allocator, width: u32, height: u32, color_type: u8, pixels: []const u8) ![]u8 {
    const channels: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.UnsupportedPng,
    };
    const stride = @as(usize, width) * channels;
    const raw = try allocator.alloc(u8, @as(usize, height) * (stride + 1));
    defer allocator.free(raw);
    for (0..height) |y| {
        raw[y * (stride + 1)] = 0;
        @memcpy(raw[y * (stride + 1) + 1 ..][0..stride], pixels[y * stride ..][0..stride]);
    }

    var aw = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    defer aw.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&aw.writer, &window, .zlib, .default);
    try compressor.writer.writeAll(raw);
    try compressor.finish();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&out, allocator, "IHDR", &ihdr);
    try appendPngChunk(&out, allocator, "IDAT", aw.written());
    try appendPngChunk(&out, allocator, "IEND", "");
    return out.toOwnedSlice(allocator);
}

test "dimensions reads every supported header" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++ "\x00\x00\x07\x80\x00\x00\x04\x38" ++ "\x08\x06\x00\x00\x00";
    const gif = "GIF89a\x40\x01\xf0\x00";
    try std.testing.expectEqual(Dimensions{ .width = 1920, .height = 1080 }, dimensions(png).?);
    try std.testing.expectEqual(Dimensions{ .width = 320, .height = 240 }, dimensions(gif).?);
    // SOI, APP0 (16 bytes), SOF0 with height 200 / width 300.
    const jpeg = "\xFF\xD8" ++ "\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00" ++ "\xFF\xC0\x00\x11\x08\x00\xC8\x01\x2C\x03";
    try std.testing.expectEqual(Dimensions{ .width = 300, .height = 200 }, dimensions(jpeg).?);
    // VP8X: canvas width-1 = 1023, height-1 = 767.
    const webp = "RIFF\x00\x00\x00\x00WEBPVP8X\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\xFF\x03\x00" ++ "\xFF\x02\x00";
    try std.testing.expectEqual(Dimensions{ .width = 1024, .height = 768 }, dimensions(webp).?);
    try std.testing.expect(dimensions("not an image") == null);
}

test "splitDataUrl returns the mime and the prefix-less payload" {
    const split = splitDataUrl("data:image/png;base64,iVBORw0KGgo=").?;
    try std.testing.expectEqualStrings("image/png", split.mime);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", split.payload);
    try std.testing.expect(splitDataUrl("https://example.com/a.png") == null);
}

test "resizePng downscales the longest side and keeps the aspect ratio" {
    const allocator = std.testing.allocator;
    const w: u32 = 2000;
    const h: u32 = 100;
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 3);
    defer allocator.free(pixels);
    @memset(pixels, 0x40);
    const png = try encodePng(allocator, w, h, 2, pixels);
    defer allocator.free(png);

    const small = try resizePng(allocator, png, max_vision_side);
    defer allocator.free(small);

    const dims = dimensions(small).?;
    try std.testing.expectEqual(@as(u32, max_vision_side), dims.width);
    try std.testing.expectEqual(@as(u32, 78), dims.height);
}

test "resizePng leaves an image already under the limit alone" {
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(u8, 8 * 8 * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0xAB);
    const png = try encodePng(allocator, 8, 8, 6, pixels);
    defer allocator.free(png);

    const same = try resizePng(allocator, png, max_vision_side);
    defer allocator.free(same);
    try std.testing.expectEqualSlices(u8, png, same);
}
