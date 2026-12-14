//! Shapes for the `@typeInfo(...).fields` lists removed in Zig 0.17.

const std = @import("std");

pub fn EnumField(comptime E: type) type {
    _ = E;
    return struct {
        name: [:0]const u8,
        value: comptime_int,
    };
}

pub fn enumFields(comptime E: type) [@typeInfo(E).@"enum".field_names.len]EnumField(E) {
    const info = @typeInfo(E).@"enum";
    var out: [info.field_names.len]EnumField(E) = undefined;
    for (info.field_names, info.field_values, 0..) |name, value, i| out[i] = .{ .name = name, .value = value };
    return out;
}

pub fn StructField(comptime T: type) type {
    _ = T;
    return struct {
        name: [:0]const u8,
        type: type,
    };
}

pub fn structFields(comptime T: type) [@typeInfo(T).@"struct".field_names.len]StructField(T) {
    const info = @typeInfo(T).@"struct";
    var out: [info.field_names.len]StructField(T) = undefined;
    inline for (info.field_names, info.field_types, 0..) |name, FieldType, i| out[i] = .{ .name = name, .type = FieldType };
    return out;
}

pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}
