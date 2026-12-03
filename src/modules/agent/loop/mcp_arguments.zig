//! Coerce MCP tool-call arguments to the JSON types the server declared in its `tools/list`. A model that emits `{"number":"16"}` for a declared INTEGER is common, and a strict server answers `invalid argument: number`; the bridge knows the schema, so it fixes the shape.

const std = @import("std");
const tool_models = @import("pabrikcore").tool_models;

/// A coerced copy of the arguments, and how many values were rewritten.
pub const Coercion = struct {
    json: []u8,
    changed: usize,
};

/// Rewrite every STRING argument that is a valid value for its declared type; null when nothing changed.
pub fn coerceArguments(
    allocator: std.mem.Allocator,
    arguments_json: []const u8,
    properties: []const tool_models.ToolProperty,
) !?Coercion {
    // Scratch lives in an arena: a coerced `.array`/`.object` is a whole parsed subtree.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch return null;
    if (root != .object) return null;

    var changed: usize = 0;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const expected = declaredType(properties, entry.key_ptr.*) orelse continue;
        const coerced = coerceValue(arena, expected, entry.value_ptr.*) orelse continue;
        entry.value_ptr.* = coerced;
        changed += 1;
    }
    if (changed == 0) return null;

    return .{ .json = try std.json.Stringify.valueAlloc(allocator, root, .{}), .changed = changed };
}

/// The `type` a tool declares for `name`, lowercased, or null when the schema says nothing.
fn declaredType(properties: []const tool_models.ToolProperty, name: []const u8) ?[]const u8 {
    for (properties) |prop| {
        if (!std.mem.eql(u8, prop.name, name)) continue;
        if (prop.type.len == 0) return null;
        return prop.type;
    }
    return null;
}

/// `value` as `expected`, or null when it is already that type or cannot be converted honestly.
fn coerceValue(arena: std.mem.Allocator, expected: []const u8, value: std.json.Value) ?std.json.Value {
    // Only a STRING is ever rewritten: a real JSON number stays a number even for a string-typed argument, because down-casting would hide the model's mistake instead of surfacing it.
    const text = switch (value) {
        .string => |s| s,
        .float => |f| return if (typeIs(expected, "integer")) integral(f) else null,
        else => return null,
    };

    if (typeIs(expected, "integer")) {
        if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .integer = n } else |_| {}
        if (std.fmt.parseFloat(f64, text)) |f| return integral(f) else |_| {}
        return null;
    }
    if (typeIs(expected, "number")) {
        if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .integer = n } else |_| {}
        if (std.fmt.parseFloat(f64, text)) |f| return .{ .float = f } else |_| {}
        return null;
    }
    if (typeIs(expected, "boolean")) {
        if (std.ascii.eqlIgnoreCase(text, "true")) return .{ .bool = true };
        if (std.ascii.eqlIgnoreCase(text, "false")) return .{ .bool = false };
        return null;
    }
    if (typeIs(expected, "array")) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
        return if (parsed == .array) parsed else null;
    }
    if (typeIs(expected, "object")) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
        return if (parsed == .object) parsed else null;
    }
    return null;
}

fn typeIs(expected: []const u8, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(expected, name);
}

/// `f` as an integer when it has no fractional part, else null.
fn integral(f: f64) ?std.json.Value {
    if (f != @trunc(f) or f > 9.007199254740992e15 or f < -9.007199254740992e15) return null;
    return .{ .integer = @intFromFloat(f) };
}

// ── tests ──

const testing = std.testing;

fn props(comptime specs: []const [2][]const u8) [specs.len]tool_models.ToolProperty {
    var out: [specs.len]tool_models.ToolProperty = undefined;
    for (specs, 0..) |spec, i| out[i] = .{ .name = spec[0], .type = spec[1], .description = "" };
    return out;
}

/// Assert the coercion output, freeing it.
fn expectCoerced(expected: []const u8, arguments_json: []const u8, properties: []const tool_models.ToolProperty) !void {
    const coerced = try coerceArguments(testing.allocator, arguments_json, properties);
    if (coerced) |c| {
        defer testing.allocator.free(c.json);
        try testing.expectEqualStrings(expected, c.json);
    } else {
        try testing.expectEqualStrings(expected, arguments_json);
    }
}

test "a stringified integer is sent as a JSON integer" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("{\"number\":16}", "{\"number\":\"16\"}", &p);
}

test "a stringified integral float is sent as a JSON integer" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("{\"number\":16}", "{\"number\":\"16.0\"}", &p);
}

test "a string that is not a number is forwarded untouched" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("{\"number\":\"sixteen\"}", "{\"number\":\"sixteen\"}", &p);
}

test "a fractional string is not silently truncated into an integer" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("{\"number\":\"1.5\"}", "{\"number\":\"1.5\"}", &p);
}

test "a stringified number stays a number for a declared number" {
    const p = props(&.{.{ "estimate", "number" }});
    try expectCoerced("{\"estimate\":1.5}", "{\"estimate\":\"1.5\"}", &p);
    try expectCoerced("{\"estimate\":2}", "{\"estimate\":\"2\"}", &p);
}

test "a stringified boolean is sent as a JSON boolean" {
    const p = props(&.{.{ "done", "boolean" }});
    try expectCoerced("{\"done\":true}", "{\"done\":\"true\"}", &p);
    try expectCoerced("{\"done\":false}", "{\"done\":\"FALSE\"}", &p);
    try expectCoerced("{\"done\":\"yes\"}", "{\"done\":\"yes\"}", &p);
}

test "a declared string never down-casts a real JSON number" {
    const p = props(&.{.{ "title", "string" }});
    try expectCoerced("{\"title\":42}", "{\"title\":42}", &p);
}

test "json written as a string is unpacked for a declared array or object" {
    const p = props(&.{ .{ "ids", "array" }, .{ "filter", "object" } });
    try expectCoerced("{\"ids\":[1,2],\"filter\":{\"a\":1}}", "{\"ids\":\"[1,2]\",\"filter\":\"{\\\"a\\\":1}\"}", &p);
}

test "untouched arguments report no change, so the caller can skip the copy" {
    const p = props(&.{ .{ "number", "integer" }, .{ "title", "string" } });
    try testing.expect(try coerceArguments(testing.allocator, "{\"number\":16,\"title\":\"x\"}", &p) == null);
    try testing.expect(try coerceArguments(testing.allocator, "{\"title\":\"x\"}", &p) == null);
}

test "an argument the schema does not declare is left alone" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("{\"other\":\"16\"}", "{\"other\":\"16\"}", &p);
}

test "arguments that are not a JSON object are left alone" {
    const p = props(&.{.{ "number", "integer" }});
    try expectCoerced("[]", "[]", &p);
    try expectCoerced("not json", "not json", &p);
}

test "coercion reports how many values it rewrote" {
    const p = props(&.{ .{ "number", "integer" }, .{ "done", "boolean" } });
    const coerced = (try coerceArguments(testing.allocator, "{\"number\":\"16\",\"done\":\"true\"}", &p)).?;
    defer testing.allocator.free(coerced.json);
    try testing.expectEqual(@as(usize, 2), coerced.changed);
    try testing.expectEqualStrings("{\"number\":16,\"done\":true}", coerced.json);
}
