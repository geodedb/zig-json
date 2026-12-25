// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! JSON Unmarshaling
//!
//! Decodes JSON into native Zig types with full type safety.
//! Supports all primitive types, structs, enums, unions, optionals, and collections.
//!
//! Features:
//! - Type-safe decoding with comptime reflection
//! - Struct field tags via json_config for custom field names
//! - Custom unmarshaler interface via jsonUnmarshal method
//! - Proper memory management with free() function

const std = @import("std");
const json = @import("json.zig");
const encode_mod = @import("encode.zig");
const number_mod = @import("number.zig");
const pointer = @import("pointer.zig");
const value_mod = @import("value.zig");

const Value = json.Value;
const Member = json.Member;
const Number = json.Number;
const FieldConfig = encode_mod.FieldConfig;
const BinaryFormat = encode_mod.BinaryFormat;

// ============================================================================
// Error Types
// ============================================================================

/// Unmarshaling error types
pub const UnmarshalError = error{
    /// JSON type doesn't match expected Zig type
    TypeMismatch,
    /// Required struct field is missing from JSON
    MissingField,
    /// JSON object contains unknown field (when ignore_unknown_fields is false)
    UnknownField,
    /// Value format is invalid (e.g., bad enum string)
    InvalidFormat,
    /// Integer value overflows target type
    IntegerOverflow,
    /// Duplicate field in JSON object
    DuplicateField,
    /// Memory allocation failed
    OutOfMemory,
    /// JSON parsing failed
    JsonParse,
};

/// Error kinds for detailed error reporting
pub const UnmarshalErrorKind = enum {
    type_mismatch,
    missing_field,
    unknown_field,
    invalid_format,
    integer_overflow,
    duplicate_field,
    json_parse,
    out_of_memory,
};

/// Detailed unmarshal error with JSON Pointer path and context
pub const UnmarshalErrorInfo = struct {
    /// JSON Pointer path to the error location (e.g., "/users/0/email")
    path: []const u8,
    /// The kind of error
    kind: UnmarshalErrorKind,
    /// Expected type or value (for diagnostics)
    expected: ?[]const u8 = null,
    /// Actual type or value found
    found: ?[]const u8 = null,
    /// Human-readable error message
    message: []const u8,
    /// `found` was allocated; `deinit` frees it.
    found_is_copy: bool = false,

    /// Free the texts of an error that this module returned, with the allocator
    /// that was given to it.
    pub fn deinit(self: UnmarshalErrorInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.found_is_copy) allocator.free(self.found.?);
    }

    /// Format error as a string
    pub fn format(self: UnmarshalErrorInfo, allocator: std.mem.Allocator) ![]u8 {
        if (self.expected != null and self.found != null) {
            return std.fmt.allocPrint(allocator, "{s} at {s}: expected {s}, found {s}", .{
                self.message, self.path, self.expected.?, self.found.?,
            });
        } else {
            return std.fmt.allocPrint(allocator, "{s} at {s}", .{ self.message, self.path });
        }
    }
};

/// Result type for unmarshaling with detailed error info
pub fn UnmarshalResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: UnmarshalErrorInfo,
    };
}

/// Helper to create an error with duped path (so path survives after defer frees original)
fn makePathError(allocator: std.mem.Allocator, path: []const u8, kind: UnmarshalErrorKind, message: []const u8, expected: ?[]const u8, found: ?[]const u8) UnmarshalErrorInfo {
    return .{
        .path = allocator.dupe(u8, path) catch "",
        .kind = kind,
        .message = message,
        .expected = expected,
        .found = found,
    };
}

/// `makePathError` with a copy of `found`, for text that belongs to the document
fn makeFoundError(allocator: std.mem.Allocator, path: []const u8, kind: UnmarshalErrorKind, message: []const u8, expected: ?[]const u8, found: []const u8) UnmarshalErrorInfo {
    var err = makePathError(allocator, path, kind, message, expected, null);
    err.found = allocator.dupe(u8, found) catch return err;
    err.found_is_copy = true;
    return err;
}

/// Unmarshaling options
pub const UnmarshalOptions = struct {
    /// Ignore unknown fields in JSON objects (default: true)
    /// Set to false to reject/error on unknown fields (strict mode)
    ignore_unknown_fields: bool = true,
    /// Use field tags from json_config for name mapping (default: true)
    use_field_tags: bool = true,
    /// Default binary decoding format for []u8 (overridable per-field)
    default_binary_format: BinaryFormat = .utf8,
    /// Allow "NaN", "Infinity", "-Infinity" strings for float fields
    allow_nan_infinity: bool = false,
    /// Match field names case-insensitively
    match_case_insensitive: bool = false,
};

/// Parse JSON string and unmarshal to type T
pub fn unmarshal(comptime T: type, allocator: std.mem.Allocator, input: []const u8) UnmarshalError!T {
    var err = json.ParseError.init();
    var doc = json.parse(allocator, input, .{}, &err) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.JsonParse;
    defer doc.deinit();

    return fromValue(T, allocator, doc.root);
}

/// Unmarshal from existing Value tree
pub fn fromValue(comptime T: type, allocator: std.mem.Allocator, value: Value) UnmarshalError!T {
    return fromValueInternal(T, allocator, value, .{});
}

/// Unmarshal with custom options
pub fn fromValueWithOptions(comptime T: type, allocator: std.mem.Allocator, value: Value, opts: UnmarshalOptions) UnmarshalError!T {
    return fromValueInternal(T, allocator, value, opts);
}

/// Parse JSON and unmarshal with detailed error information
pub fn unmarshalWithInfo(comptime T: type, allocator: std.mem.Allocator, input: []const u8) UnmarshalResult(T) {
    var err = json.ParseError.init();
    var doc = json.parse(allocator, input, .{}, &err) catch |e| {
        if (e == error.OutOfMemory) return .{ .err = .{ .path = "", .kind = .out_of_memory, .message = "Out of memory" } };
        return .{ .err = .{
            .path = "",
            .kind = .json_parse,
            .message = "JSON parsing failed",
            .expected = null,
            .found = null,
        } };
    };
    defer doc.deinit();

    return fromValueWithInfo(T, allocator, doc.root, .{});
}

/// Unmarshal from Value with detailed error information
pub fn fromValueWithInfo(comptime T: type, allocator: std.mem.Allocator, value: Value, opts: UnmarshalOptions) UnmarshalResult(T) {
    return fromValueInternalWithPath(T, allocator, value, opts, "");
}

/// Free memory allocated during unmarshaling
pub fn free(comptime T: type, allocator: std.mem.Allocator, value: *T) void {
    freeInternal(T, allocator, value);
}

// ============================================================================
// Internal implementation
// ============================================================================

fn fromValueInternal(comptime T: type, allocator: std.mem.Allocator, value: Value, opts: UnmarshalOptions) UnmarshalError!T {
    const info = @typeInfo(T);

    // A copy, since the document can be freed before the result
    if (T == Value) return cloneValue(allocator, value);
    if (T == Number) {
        if (value != .num) return error.TypeMismatch;
        return (try cloneValue(allocator, value)).num;
    }

    // Check for custom unmarshaler first
    if (comptime encode_mod.hasJsonUnmarshal(T)) {
        return T.jsonUnmarshal(allocator, value) catch |err| return if (@as(anyerror, err) == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    }

    switch (info) {
        .bool => {
            if (value != .bool) return error.TypeMismatch;
            return value.bool;
        },

        .int => {
            if (value != .num) return error.TypeMismatch;
            return numberToInt(T, value.num) catch return error.IntegerOverflow;
        },

        .float => {
            if (value == .num) {
                return numberToFloat(T, value.num) catch return error.InvalidFormat;
            } else if (value == .str and opts.allow_nan_infinity) {
                return parseNanInfinity(T, value.str) orelse return error.InvalidFormat;
            }
            return error.TypeMismatch;
        },

        .optional => |opt| {
            if (value == .null) return null;
            return try fromValueInternal(opt.child, allocator, value, opts);
        },

        .pointer => |ptr| {
            switch (ptr.size) {
                .slice => {
                    if (ptr.child == u8) {
                        // String type - decode based on binary format
                        if (value != .str) return error.TypeMismatch;
                        return decodeBinary(allocator, value.str, opts.default_binary_format) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
                    } else {
                        // Array of other type
                        if (value != .arr) return error.TypeMismatch;
                        var result = allocator.alloc(ptr.child, value.arr.len) catch return error.OutOfMemory;
                        // Free already-built elements (and the spine) if an element
                        // fails mid-build (ASR-011), not just the backing array.
                        var built: usize = 0;
                        errdefer {
                            for (result[0..built]) |*el| freeInternal(ptr.child, allocator, el);
                            allocator.free(result);
                        }

                        for (value.arr, 0..) |item, i| {
                            result[i] = try fromValueInternal(ptr.child, allocator, item, opts);
                            built = i + 1;
                        }
                        return result;
                    }
                },
                .one => {
                    // Pointer to single value - allocate and decode
                    const ptr_val = allocator.create(ptr.child) catch return error.OutOfMemory;
                    errdefer allocator.destroy(ptr_val);
                    ptr_val.* = try fromValueInternal(ptr.child, allocator, value, opts);
                    return ptr_val;
                },
                else => return error.TypeMismatch,
            }
        },

        .array => |arr| {
            if (arr.child == u8) {
                // Fixed-size string
                if (value != .str) return error.TypeMismatch;
                if (value.str.len != arr.len) return error.InvalidFormat;
                var result: [arr.len]u8 = undefined;
                @memcpy(&result, value.str);
                return result;
            } else {
                // Fixed-size array
                if (value != .arr) return error.TypeMismatch;
                if (value.arr.len != arr.len) return error.InvalidFormat;
                var result: [arr.len]arr.child = undefined;
                // Free already-built elements if a later element fails (ASR-011).
                var built: usize = 0;
                errdefer for (result[0..built]) |*el| freeInternal(arr.child, allocator, el);
                for (value.arr, 0..) |item, i| {
                    result[i] = try fromValueInternal(arr.child, allocator, item, opts);
                    built = i + 1;
                }
                return result;
            }
        },

        .@"struct" => |s| {
            if (value != .obj) return error.TypeMismatch;
            return unmarshalStruct(T, s, allocator, value.obj, opts, false);
        },

        .@"enum" => {
            if (value == .str) {
                return std.meta.stringToEnum(T, value.str) orelse return error.InvalidFormat;
            } else if (value == .num) {
                const int_val = numberToInt(std.meta.Tag(T), value.num) catch return error.IntegerOverflow;
                // Checked conversion: rejects in-range-but-undefined values of
                // exhaustive enums (NEW-002). For non-exhaustive enums every
                // in-range integer is a valid tag, so fromInt returns it.
                return std.enums.fromInt(T, int_val) orelse return error.InvalidFormat;
            }
            return error.TypeMismatch;
        },

        .@"union" => |u| {
            if (u.tag_type) |_| {
                return unmarshalTaggedUnion(T, u, allocator, value, opts);
            }
            return error.TypeMismatch;
        },

        .void => {
            if (value != .null) return error.TypeMismatch;
            return {};
        },

        .null => {
            if (value != .null) return error.TypeMismatch;
            return null;
        },

        else => @compileError("Cannot unmarshal type: " ++ @typeName(T)),
    }
}

/// Internal unmarshaling with path tracking for detailed errors
fn fromValueInternalWithPath(comptime T: type, allocator: std.mem.Allocator, value: Value, opts: UnmarshalOptions, path: []const u8) UnmarshalResult(T) {
    const info = @typeInfo(T);

    if (T == Value or T == Number) {
        if (fromValueInternal(T, allocator, value, opts)) |copy| return .{ .ok = copy } else |err| switch (err) {
            error.OutOfMemory => return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory", null, null) },
            error.TypeMismatch => return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "number", valueTypeName(value)) },
            else => return .{ .err = makePathError(allocator, path, .json_parse, "Nesting too deep", null, null) },
        }
    }

    // Check for custom unmarshaler first
    if (comptime encode_mod.hasJsonUnmarshal(T)) {
        const result = T.jsonUnmarshal(allocator, value) catch |err| {
            if (@as(anyerror, err) == error.OutOfMemory) return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory", null, null) };
            return .{ .err = makePathError(allocator, path, .invalid_format, "Custom unmarshaler failed", @typeName(T), valueTypeName(value)) };
        };
        return .{ .ok = result };
    }

    switch (info) {
        .bool => {
            if (value != .bool) {
                return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "bool", valueTypeName(value)) };
            }
            return .{ .ok = value.bool };
        },

        .int => {
            if (value != .num) {
                return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "number", valueTypeName(value)) };
            }
            const result = numberToInt(T, value.num) catch {
                return .{ .err = makeFoundError(allocator, path, .integer_overflow, "Integer overflow", @typeName(T), value.num.lexeme) };
            };
            return .{ .ok = result };
        },

        .float => {
            if (value == .num) {
                const result = numberToFloat(T, value.num) catch {
                    return .{ .err = makeFoundError(allocator, path, .invalid_format, "Invalid float format", @typeName(T), value.num.lexeme) };
                };
                return .{ .ok = result };
            } else if (value == .str and opts.allow_nan_infinity) {
                if (parseNanInfinity(T, value.str)) |result| {
                    return .{ .ok = result };
                }
                return .{ .err = makeFoundError(allocator, path, .invalid_format, "Invalid NaN/Infinity string", "NaN, Infinity, or -Infinity", value.str) };
            }
            return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "number", valueTypeName(value)) };
        },

        .optional => |opt| {
            if (value == .null) return .{ .ok = null };
            const child_result = fromValueInternalWithPath(opt.child, allocator, value, opts, path);
            switch (child_result) {
                .ok => |v| return .{ .ok = v },
                .err => |e| return .{ .err = e },
            }
        },

        .pointer => |ptr| {
            switch (ptr.size) {
                .slice => {
                    if (ptr.child == u8) {
                        if (value != .str) {
                            return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "string", valueTypeName(value)) };
                        }
                        const result = decodeBinary(allocator, value.str, opts.default_binary_format) catch |e| {
                            if (e == error.OutOfMemory) return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory", null, null) };
                            return .{ .err = makePathError(allocator, path, .invalid_format, "Binary decode failed", null, null) };
                        };
                        return .{ .ok = result };
                    } else {
                        if (value != .arr) {
                            return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "array", valueTypeName(value)) };
                        }
                        var result = allocator.alloc(ptr.child, value.arr.len) catch {
                            return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory", null, null) };
                        };
                        // This function returns a result union (not an error union),
                        // so errdefer does not fire on `.err` returns. Free the
                        // already-built elements and the spine explicitly (ASR-011).
                        var built: usize = 0;

                        for (value.arr, 0..) |item, i| {
                            const item_path = pointer.appendIndex(path, i, allocator) catch {
                                for (result[0..built]) |*el| freeInternal(ptr.child, allocator, el);
                                allocator.free(result);
                                return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory building path", null, null) };
                            };
                            defer allocator.free(item_path);

                            const item_result = fromValueInternalWithPath(ptr.child, allocator, item, opts, item_path);
                            switch (item_result) {
                                .ok => |v| {
                                    result[i] = v;
                                    built = i + 1;
                                },
                                .err => |e| {
                                    for (result[0..built]) |*el| freeInternal(ptr.child, allocator, el);
                                    allocator.free(result);
                                    return .{ .err = e };
                                },
                            }
                        }
                        return .{ .ok = result };
                    }
                },
                .one => {
                    const ptr_val = allocator.create(ptr.child) catch {
                        return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory", null, null) };
                    };
                    errdefer allocator.destroy(ptr_val);
                    const child_result = fromValueInternalWithPath(ptr.child, allocator, value, opts, path);
                    switch (child_result) {
                        .ok => |v| {
                            ptr_val.* = v;
                            return .{ .ok = ptr_val };
                        },
                        // This function returns a result union (not an error
                        // union), so `errdefer` does not fire on `.err`
                        // returns. Free the pointee explicitly before
                        // returning the error (NASR-004), matching the
                        // slice/array branches above.
                        .err => |e| {
                            allocator.destroy(ptr_val);
                            return .{ .err = e };
                        },
                    }
                },
                else => return .{ .err = makePathError(allocator, path, .type_mismatch, "Unsupported pointer type", @typeName(T), null) },
            }
        },

        .array => |arr| {
            if (arr.child == u8) {
                if (value != .str) {
                    return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "string", valueTypeName(value)) };
                }
                if (value.str.len != arr.len) {
                    return .{ .err = makePathError(allocator, path, .invalid_format, "String length mismatch", null, null) };
                }
                var result: [arr.len]u8 = undefined;
                @memcpy(&result, value.str);
                return .{ .ok = result };
            } else {
                if (value != .arr) {
                    return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "array", valueTypeName(value)) };
                }
                if (value.arr.len != arr.len) {
                    return .{ .err = makePathError(allocator, path, .invalid_format, "Array length mismatch", null, null) };
                }
                var result: [arr.len]arr.child = undefined;
                // Free already-built elements on error (ASR-011); errdefer does not
                // fire here because the function returns a result union, not an error.
                var built: usize = 0;
                for (value.arr, 0..) |item, i| {
                    const item_path = pointer.appendIndex(path, i, allocator) catch {
                        for (result[0..built]) |*el| freeInternal(arr.child, allocator, el);
                        return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory building path", null, null) };
                    };
                    defer allocator.free(item_path);

                    const item_result = fromValueInternalWithPath(arr.child, allocator, item, opts, item_path);
                    switch (item_result) {
                        .ok => |v| {
                            result[i] = v;
                            built = i + 1;
                        },
                        .err => |e| {
                            for (result[0..built]) |*el| freeInternal(arr.child, allocator, el);
                            return .{ .err = e };
                        },
                    }
                }
                return .{ .ok = result };
            }
        },

        .@"struct" => |s| {
            if (value != .obj) {
                return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "object", valueTypeName(value)) };
            }
            return unmarshalStructWithPath(T, s, allocator, value.obj, opts, path, false);
        },

        .@"enum" => {
            if (value == .str) {
                const result = std.meta.stringToEnum(T, value.str) orelse {
                    return .{ .err = makeFoundError(allocator, path, .invalid_format, "Invalid enum value", @typeName(T), value.str) };
                };
                return .{ .ok = result };
            } else if (value == .num) {
                const int_val = numberToInt(std.meta.Tag(T), value.num) catch {
                    return .{ .err = makeFoundError(allocator, path, .integer_overflow, "Enum integer overflow", @typeName(T), value.num.lexeme) };
                };
                // Checked conversion: rejects in-range-but-undefined values of
                // exhaustive enums (NEW-002). Non-exhaustive enums accept any
                // in-range integer.
                const result = std.enums.fromInt(T, int_val) orelse {
                    return .{ .err = makeFoundError(allocator, path, .invalid_format, "Invalid enum value", @typeName(T), value.num.lexeme) };
                };
                return .{ .ok = result };
            }
            return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "string or number", valueTypeName(value)) };
        },

        .@"union" => |u| {
            if (u.tag_type) |_| {
                return unmarshalTaggedUnionWithPath(T, u, allocator, value, opts, path);
            }
            return .{ .err = makePathError(allocator, path, .type_mismatch, "Untagged unions not supported", @typeName(T), null) };
        },

        .void => {
            if (value != .null) {
                return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "null", valueTypeName(value)) };
            }
            return .{ .ok = {} };
        },

        .null => {
            if (value != .null) {
                return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "null", valueTypeName(value)) };
            }
            return .{ .ok = null };
        },

        else => @compileError("Cannot unmarshal type: " ++ @typeName(T)),
    }
}

/// Get JSON value type name for error messages
fn valueTypeName(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .num => "number",
        .str => "string",
        .arr => "array",
        .obj => "object",
    };
}

fn unmarshalStruct(
    comptime T: type,
    comptime s: std.builtin.Type.Struct,
    allocator: std.mem.Allocator,
    obj: []const Member,
    opts: UnmarshalOptions,
    /// T is an inline field, and `obj` has members of other structs too.
    comptime is_inline: bool,
) UnmarshalError!T {
    // SONNY-2417: the `inline for` loops below spend about 10 backward
    // branches of this function's comptime quota per field (measured on Zig
    // 0.16.0), so the default 1,000 ran out at about 100 fields. 64 per field
    // leaves 6x headroom at any width.
    @setEvalBranchQuota(1_000 + 64 * s.fields.len);
    const unknown_field_idx = comptime findUnknownFieldIndex(T, s);
    var result: T = undefined;
    // The fields that hold a value from the document. If a later field or
    // member fails, they are freed before the error propagates (ASR-011).
    var fields_found: [s.fields.len]bool = [_]bool{false} ** s.fields.len;
    errdefer freePopulatedFields(T, s, allocator, &result, fields_found);

    for (obj) |member| {
        if (!is_inline and unknown_field_idx == null and !opts.ignore_unknown_fields) {
            if (!structHasKey(T, member.k, opts.match_case_insensitive)) return error.UnknownField;
        }
        inline for (s.fields, 0..) |field, i| {
            const field_cfg = comptime getFieldConfig(T, field.name);
            const json_name = comptime getJsonFieldName(T, field.name);
            if (comptime !field_cfg.skip and !field_cfg.unknown and InlineStruct(T, field) == null) {
                if (matchFieldName(member.k, json_name, opts.match_case_insensitive)) {
                    const value = try fromValueInternal(field.type, allocator, member.v, opts);
                    // The last member with the name counts.
                    if (fields_found[i]) freeInternal(field.type, allocator, &@field(result, field.name));
                    @field(result, field.name) = value;
                    fields_found[i] = true;
                }
            }
        }
    }

    // Fill the inline fields, check required fields and set defaults.
    inline for (s.fields, 0..) |field, i| {
        const field_cfg = comptime getFieldConfig(T, field.name);
        const Inline = comptime InlineStruct(T, field);
        if (comptime field_cfg.unknown) {
            // Assigned below
        } else if (Inline != null and fillsInline(field, Inline.?, obj, opts)) {
            @field(result, field.name) = try unmarshalStruct(Inline.?, @typeInfo(Inline.?).@"struct", allocator, obj, opts, true);
            fields_found[i] = true;
        } else if (!fields_found[i]) {
            if (!setDefault(field, field_cfg, &@field(result, field.name))) return error.MissingField;
        }
    }

    if (unknown_field_idx) |idx| {
        const field = s.fields[idx];
        @field(result, field.name) = try collectUnknown(T, field.type, allocator, if (is_inline) &.{} else obj, opts);
    }
    return result;
}

/// The struct whose fields an inline field contributes, or null
fn InlineStruct(comptime T: type, comptime field: std.builtin.Type.StructField) ?type {
    const field_cfg = getFieldConfig(T, field.name);
    if (!field_cfg.@"inline" or field_cfg.skip or field_cfg.unknown) return null;
    const Child = switch (@typeInfo(field.type)) {
        .optional => |opt| opt.child,
        else => field.type,
    };
    return if (@typeInfo(Child) == .@"struct") Child else null;
}

/// Whether an inline field is read from the document. An optional field and one
/// with a default value need at least one member for that.
fn fillsInline(comptime field: std.builtin.Type.StructField, comptime Child: type, obj: []const Member, opts: UnmarshalOptions) bool {
    if (comptime @typeInfo(field.type) != .optional and field.default_value_ptr == null) return true;
    for (obj) |member| {
        if (structHasKey(Child, member.k, opts.match_case_insensitive)) return true;
    }
    return false;
}

/// Set a field that has no member. Returns false if the field is required.
fn setDefault(comptime field: std.builtin.Type.StructField, comptime field_cfg: FieldConfig, result: *field.type) bool {
    if (comptime field.default_value_ptr) |default_ptr| {
        const default_val: *const field.type = @ptrCast(@alignCast(default_ptr));
        result.* = default_val.*;
    } else if (comptime field_cfg.skip) {
        // Skipped field without default - zero initialize
        result.* = std.mem.zeroes(field.type);
    } else if (@typeInfo(field.type) == .optional) {
        result.* = null;
    } else {
        return false;
    }
    return true;
}

/// Free the owned heap memory of struct fields that were already populated when
/// an error occurred mid-unmarshal (ASR-011). Only fields flagged in `owned` are
/// freed; default/null/primitive fields are left untouched. Reuses freeInternal.
///
/// `unknown`/`skip`-configured fields are excluded at comptime: they are never
/// flagged owned, and their types (e.g. []Member, StringHashMap(Value)) are not
/// freeInternal-compatible, so we must not even instantiate freeInternal for them.
fn freePopulatedFields(
    comptime T: type,
    comptime s: std.builtin.Type.Struct,
    allocator: std.mem.Allocator,
    result: *T,
    owned: [s.fields.len]bool,
) void {
    inline for (s.fields, 0..) |field, i| {
        const field_cfg = comptime getFieldConfig(T, field.name);
        if (comptime field_cfg.unknown or field_cfg.skip) continue;
        if (owned[i]) {
            freeInternal(field.type, allocator, &@field(result.*, field.name));
        }
    }
}

/// Find the index of the unknown field (if any)
fn findUnknownFieldIndex(comptime T: type, comptime s: std.builtin.Type.Struct) ?usize {
    inline for (s.fields, 0..) |field, i| {
        const field_cfg = comptime getFieldConfig(T, field.name);
        if (field_cfg.unknown) {
            return i;
        }
    }
    return null;
}

/// Check if a type is StringHashMap(Value)
fn isStringHashMapValue(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    // Check if it's a StringHashMap by looking for characteristic methods
    if (!@hasDecl(T, "put") or !@hasDecl(T, "get") or !@hasDecl(T, "iterator")) return false;
    // Check if it has the right key/value types by checking the KV type
    if (@hasDecl(T, "KV")) {
        const KV = T.KV;
        const kv_info = @typeInfo(KV);
        if (kv_info == .@"struct") {
            inline for (kv_info.@"struct".fields) |field| {
                if (std.mem.eql(u8, field.name, "key") and field.type == []const u8) {
                    // Found key field with correct type
                } else if (std.mem.eql(u8, field.name, "value") and field.type == Value) {
                    return true;
                }
            }
        }
    }
    return false;
}

/// Copy the members that no field of T takes to a []Member or a
/// StringHashMap(Value), or to an optional of them, which is null without members
fn collectUnknown(
    comptime T: type,
    comptime FieldType: type,
    allocator: std.mem.Allocator,
    obj: []const Member,
    opts: UnmarshalOptions,
) UnmarshalError!FieldType {
    const is_optional = @typeInfo(FieldType) == .optional;
    const Container = if (is_optional) @typeInfo(FieldType).optional.child else FieldType;

    if (comptime isStringHashMapValue(Container)) {
        var map = Container.init(allocator);
        errdefer freeStringHashMap(allocator, &map);
        for (obj) |member| {
            if (structHasKey(T, member.k, opts.match_case_insensitive)) continue;
            const copy = try cloneMember(allocator, member);
            const entry = map.getOrPut(copy.k) catch {
                value_mod.freeMember(allocator, copy);
                return error.OutOfMemory;
            };
            if (entry.found_existing) {
                allocator.free(copy.k);
                value_mod.free(allocator, entry.value_ptr.*);
            }
            entry.value_ptr.* = copy.v;
        }
        return if (is_optional and map.count() == 0) null else map;
    }

    var list: std.ArrayList(Member) = .empty;
    errdefer {
        for (list.items) |member| value_mod.freeMember(allocator, member);
        list.deinit(allocator);
    }
    for (obj) |member| {
        if (structHasKey(T, member.k, opts.match_case_insensitive)) continue;
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(try cloneMember(allocator, member));
    }
    if (is_optional and list.items.len == 0) return null;
    return try list.toOwnedSlice(allocator);
}

fn freeStringHashMap(allocator: std.mem.Allocator, map: anytype) void {
    var entries = map.iterator();
    while (entries.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        value_mod.free(allocator, entry.value_ptr.*);
    }
    map.deinit();
}

/// Maximum recursion depth when deep-cloning a caller-supplied Value tree during
/// unknown-field capture (ASR-011 part 2). The JSON parser caps parsed trees at
/// 256, but a caller can hand-build a deeper Value and feed it to a struct with an
/// `unknown` field. This bound prevents unbounded recursion / stack overflow.
const max_clone_depth: usize = 512;

/// Copy a value for a field. Nesting that is too deep is folded into the
/// existing JsonParse variant to avoid widening the public UnmarshalError set.
fn cloneValue(allocator: std.mem.Allocator, value: Value) error{ OutOfMemory, JsonParse }!Value {
    return value_mod.cloneBounded(allocator, value, max_clone_depth) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.DepthLimit => error.JsonParse,
    };
}

/// Deep clone a Member (key and value)
fn cloneMember(allocator: std.mem.Allocator, member: Member) error{ OutOfMemory, JsonParse }!Member {
    const k = try allocator.dupe(u8, member.k);
    errdefer allocator.free(k);
    return .{ .k = k, .v = try cloneValue(allocator, member.v) };
}

/// Whether a field of a struct takes the member `key`
fn structHasKey(comptime T: type, key: []const u8, case_insensitive: bool) bool {
    const s = @typeInfo(T).@"struct";
    @setEvalBranchQuota(1_000 + 64 * s.fields.len);

    inline for (s.fields) |field| {
        const field_cfg = comptime getFieldConfig(T, field.name);
        if (comptime field_cfg.skip or field_cfg.unknown) {
            // Takes no member by its name
        } else if (comptime InlineStruct(T, field)) |Child| {
            if (structHasKey(Child, key, case_insensitive)) return true;
        } else if (matchFieldName(key, comptime getJsonFieldName(T, field.name), case_insensitive)) {
            return true;
        }
    }
    return false;
}

fn unmarshalTaggedUnion(
    comptime T: type,
    comptime u: std.builtin.Type.Union,
    allocator: std.mem.Allocator,
    value: Value,
    opts: UnmarshalOptions,
) UnmarshalError!T {
    if (value != .obj) return error.TypeMismatch;
    if (value.obj.len != 1) return error.InvalidFormat;

    const member = value.obj[0];

    inline for (u.fields) |field| {
        if (std.mem.eql(u8, field.name, member.k)) {
            if (field.type == void) {
                return @unionInit(T, field.name, {});
            } else {
                const payload = try fromValueInternal(field.type, allocator, member.v, opts);
                return @unionInit(T, field.name, payload);
            }
        }
    }

    return error.InvalidFormat;
}

/// Struct unmarshaling with path tracking
fn unmarshalStructWithPath(
    comptime T: type,
    comptime s: std.builtin.Type.Struct,
    allocator: std.mem.Allocator,
    obj: []const Member,
    opts: UnmarshalOptions,
    path: []const u8,
    /// See `unmarshalStruct`.
    comptime is_inline: bool,
) UnmarshalResult(T) {
    var result: T = undefined;
    // The fields that hold a value from the document. They are freed if a later
    // field or member fails (ASR-011).
    var fields_found: [s.fields.len]bool = [_]bool{false} ** s.fields.len;
    if (fillStructWithPath(T, s, allocator, &result, &fields_found, obj, opts, path, is_inline)) |err| {
        freePopulatedFields(T, s, allocator, &result, fields_found);
        return .{ .err = err };
    }
    return .{ .ok = result };
}

/// Counterpart of `unmarshalStruct`. Returns the error, if there is one.
fn fillStructWithPath(
    comptime T: type,
    comptime s: std.builtin.Type.Struct,
    allocator: std.mem.Allocator,
    result: *T,
    fields_found: *[s.fields.len]bool,
    obj: []const Member,
    opts: UnmarshalOptions,
    path: []const u8,
    comptime is_inline: bool,
) ?UnmarshalErrorInfo {
    // SONNY-2417: about 9 backward branches per field here; see
    // unmarshalStruct.
    @setEvalBranchQuota(1_000 + 64 * s.fields.len);
    const unknown_field_idx = comptime findUnknownFieldIndex(T, s);

    for (obj) |member| {
        if (!is_inline and unknown_field_idx == null and !opts.ignore_unknown_fields) {
            if (!structHasKey(T, member.k, opts.match_case_insensitive)) {
                return makeFoundError(allocator, path, .unknown_field, "Unknown field", null, member.k);
            }
        }
        inline for (s.fields, 0..) |field, i| {
            const field_cfg = comptime getFieldConfig(T, field.name);
            const json_name = comptime getJsonFieldName(T, field.name);
            if (comptime !field_cfg.skip and !field_cfg.unknown and InlineStruct(T, field) == null) {
                if (matchFieldName(member.k, json_name, opts.match_case_insensitive)) {
                    const field_path = pointer.append(path, json_name, allocator) catch {
                        return makePathError(allocator, path, .out_of_memory, "Out of memory building path", null, null);
                    };
                    defer allocator.free(field_path);

                    switch (fromValueInternalWithPath(field.type, allocator, member.v, opts, field_path)) {
                        .ok => |value| {
                            // The last member with the name counts.
                            if (fields_found[i]) freeInternal(field.type, allocator, &@field(result, field.name));
                            @field(result, field.name) = value;
                            fields_found[i] = true;
                        },
                        .err => |e| return e,
                    }
                }
            }
        }
    }

    // Fill the inline fields, check required fields and set defaults.
    inline for (s.fields, 0..) |field, i| {
        const field_cfg = comptime getFieldConfig(T, field.name);
        const Inline = comptime InlineStruct(T, field);
        if (comptime field_cfg.unknown) {
            // Assigned below
        } else if (Inline != null and fillsInline(field, Inline.?, obj, opts)) {
            switch (unmarshalStructWithPath(Inline.?, @typeInfo(Inline.?).@"struct", allocator, obj, opts, path, true)) {
                .ok => |value| @field(result, field.name) = value,
                .err => |e| return e,
            }
            fields_found[i] = true;
        } else if (!fields_found[i]) {
            if (!setDefault(field, field_cfg, &@field(result, field.name))) {
                return makePathError(allocator, path, .missing_field, "Missing required field", field.name, null);
            }
        }
    }

    if (unknown_field_idx) |idx| {
        const field = s.fields[idx];
        @field(result, field.name) = collectUnknown(T, field.type, allocator, if (is_inline) &.{} else obj, opts) catch |err| {
            if (err == error.OutOfMemory) return makePathError(allocator, path, .out_of_memory, "Out of memory", null, null);
            return makePathError(allocator, path, .json_parse, "Nesting too deep", null, null);
        };
    }
    return null;
}

/// Tagged union unmarshaling with path tracking
fn unmarshalTaggedUnionWithPath(
    comptime T: type,
    comptime u: std.builtin.Type.Union,
    allocator: std.mem.Allocator,
    value: Value,
    opts: UnmarshalOptions,
    path: []const u8,
) UnmarshalResult(T) {
    if (value != .obj) {
        return .{ .err = makePathError(allocator, path, .type_mismatch, "Type mismatch", "object", valueTypeName(value)) };
    }
    if (value.obj.len != 1) {
        return .{ .err = makePathError(allocator, path, .invalid_format, "Tagged union must have exactly one field", null, null) };
    }

    const member = value.obj[0];

    inline for (u.fields) |field| {
        if (std.mem.eql(u8, field.name, member.k)) {
            if (field.type == void) {
                return .{ .ok = @unionInit(T, field.name, {}) };
            } else {
                const field_path = pointer.append(path, field.name, allocator) catch {
                    return .{ .err = makePathError(allocator, path, .out_of_memory, "Out of memory building path", null, null) };
                };
                defer allocator.free(field_path);

                const payload_result = fromValueInternalWithPath(field.type, allocator, member.v, opts, field_path);
                switch (payload_result) {
                    .ok => |payload| return .{ .ok = @unionInit(T, field.name, payload) },
                    .err => |e| return .{ .err = e },
                }
            }
        }
    }

    return .{ .err = makeFoundError(allocator, path, .invalid_format, "Unknown union variant", @typeName(T), member.k) };
}

/// Get JSON field name from json_config or use field name
fn getJsonFieldName(comptime T: type, comptime field_name: []const u8) []const u8 {
    const cfg = getFieldConfig(T, field_name);
    return cfg.name orelse field_name;
}

/// Get field config for a field if json_config is defined
fn getFieldConfig(comptime T: type, comptime field_name: []const u8) FieldConfig {
    if (@hasDecl(T, "json_config")) {
        const config = T.json_config;
        const ConfigType = @TypeOf(config);
        if (@hasField(ConfigType, field_name)) {
            return @field(config, field_name);
        }
    }
    return .{};
}

/// The integer a number stands for, whatever its notation (1.0, 1e2)
fn numberToInt(comptime T: type, num: Number) !T {
    // Wide enough for a value in the range of T with one more digit
    const Wide = std.meta.Int(.signed, @bitSizeOf(T) + 8);
    // NaN and Infinity of JSON5, or a number built by the caller
    if (num.digits.len == 0) return std.fmt.parseInt(T, num.lexeme, 10) catch error.InvalidFormat;
    var result: Wide = 0;
    for (num.digits) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidFormat;
        result = try appendDigit(T, Wide, result, @intCast(c - '0'));
    }
    if (result == 0) return 0;
    if (num.exp10 < 0) return error.InvalidFormat;
    for (0..@intCast(num.exp10)) |_| result = try appendDigit(T, Wide, result, 0);
    return std.math.cast(T, if (num.sign < 0) -result else result) orelse error.IntegerOverflow;
}

/// Fails once the magnitude exceeds that of every T, which is before Wide
/// overflows, and which ends the loops above early.
fn appendDigit(comptime T: type, comptime Wide: type, value: Wide, digit: u4) !Wide {
    const result = value * 10 + digit;
    return if (result > @as(Wide, 1) << @bitSizeOf(T)) error.IntegerOverflow else result;
}

fn numberToFloat(comptime T: type, num: Number) !T {
    const result = std.fmt.parseFloat(T, num.lexeme) catch return error.InvalidFormat;
    // The infinity of JSON5 has no digits.
    if (std.math.isInf(result) and num.digits.len > 0 and std.ascii.isDigit(num.digits[0])) return error.InvalidFormat;
    return result;
}

/// Parse NaN/Infinity string to float
fn parseNanInfinity(comptime T: type, str: []const u8) ?T {
    if (std.mem.eql(u8, str, "NaN")) {
        return std.math.nan(T);
    } else if (std.mem.eql(u8, str, "Infinity")) {
        return std.math.inf(T);
    } else if (std.mem.eql(u8, str, "-Infinity")) {
        return -std.math.inf(T);
    }
    return null;
}

/// Decode binary data from string based on format
fn decodeBinary(allocator: std.mem.Allocator, str: []const u8, format: BinaryFormat) ![]u8 {
    switch (format) {
        .utf8 => {
            // Just duplicate the string as-is
            return allocator.dupe(u8, str);
        },
        .base64 => {
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(str) catch return error.InvalidFormat;
            const buf = allocator.alloc(u8, size) catch return error.OutOfMemory;
            errdefer allocator.free(buf);
            decoder.decode(buf, str) catch return error.InvalidFormat;
            return buf;
        },
        .base64url => {
            const decoder = std.base64.url_safe_no_pad.Decoder;
            const size = decoder.calcSizeForSlice(str) catch return error.InvalidFormat;
            const buf = allocator.alloc(u8, size) catch return error.OutOfMemory;
            errdefer allocator.free(buf);
            decoder.decode(buf, str) catch return error.InvalidFormat;
            return buf;
        },
        .hex, .hex_upper => {
            // Hex decode: 2 chars per byte
            if (str.len % 2 != 0) return error.InvalidFormat;
            const size = str.len / 2;
            const buf = allocator.alloc(u8, size) catch return error.OutOfMemory;
            errdefer allocator.free(buf);
            for (0..size) |i| {
                const high = hexValue(str[i * 2]) orelse return error.InvalidFormat;
                const low = hexValue(str[i * 2 + 1]) orelse return error.InvalidFormat;
                buf[i] = (high << 4) | low;
            }
            return buf;
        },
        .base32 => {
            // Base32 decode: 8 chars -> 5 bytes
            const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
            // Remove padding and calculate size
            var len = str.len;
            while (len > 0 and str[len - 1] == '=') len -= 1;
            const out_size = (len * 5) / 8;
            const buf = allocator.alloc(u8, out_size) catch return error.OutOfMemory;
            errdefer allocator.free(buf);

            var acc: u64 = 0;
            var bits: u6 = 0;
            var out_idx: usize = 0;
            for (str[0..len]) |c| {
                const val = std.mem.indexOfScalar(u8, alphabet, std.ascii.toUpper(c)) orelse return error.InvalidFormat;
                acc = (acc << 5) | val;
                bits += 5;
                if (bits >= 8) {
                    bits -= 8;
                    buf[out_idx] = @truncate(acc >> bits);
                    out_idx += 1;
                }
            }
            return buf;
        },
    }
}

/// Convert hex character to value
fn hexValue(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

/// Case-insensitive string comparison
fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

/// Match field name with optional case-insensitivity
fn matchFieldName(json_key: []const u8, comptime field_name: []const u8, case_insensitive: bool) bool {
    if (case_insensitive) {
        return eqlIgnoreCase(json_key, field_name);
    } else {
        return std.mem.eql(u8, json_key, field_name);
    }
}

// ============================================================================
// Memory freeing
// ============================================================================

// Missing fields borrow their compile-time defaults. Compare addresses,
// never contents: an explicitly supplied equal string is still owned.
fn usesOnlyDefaultStorage(comptime T: type, current: T, default: T) bool {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => current.ptr == default.ptr,
            .one => current == default,
            else => false,
        },
        .optional => |opt| if (current) |v| if (default) |d| usesOnlyDefaultStorage(opt.child, v, d) else false else true,
        .@"struct" => |s| {
            inline for (s.fields) |field| {
                if (!usesOnlyDefaultStorage(field.type, @field(current, field.name), @field(default, field.name))) return false;
            }
            return true;
        },
        .array => |arr| {
            for (current, default) |value, original| {
                if (!usesOnlyDefaultStorage(arr.child, value, original)) return false;
            }
            return true;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return false;
            if (std.meta.activeTag(current) != std.meta.activeTag(default)) return false;
            switch (current) {
                inline else => |payload, tag| return usesOnlyDefaultStorage(@TypeOf(payload), payload, @field(default, @tagName(tag))),
            }
        },
        // Scalars have no allocations to release.
        else => true,
    };
}

fn freeInternal(comptime T: type, allocator: std.mem.Allocator, value: *T) void {
    const info = @typeInfo(T);

    if (T == Value) return value_mod.free(allocator, value.*);
    if (T == Number) return value_mod.free(allocator, .{ .num = value.* });
    if (comptime isStringHashMapValue(T)) return freeStringHashMap(allocator, value);

    switch (info) {
        .pointer => |ptr| {
            // SONNY-2443: a []const T or *const T field only promises that
            // callers will not write through it. Where unmarshal allocated the
            // memory (allocator.alloc/create, then filled it in), dropping the
            // const to free it is sound, and without the casts no struct with
            // such a field could be unmarshaled at all: json.free and the
            // ASR-011 cleanup instantiate this for every field.
            //
            switch (ptr.size) {
                .slice => {
                    if (ptr.child != u8) {
                        // Free nested allocations in slice elements
                        for (value.*) |*item| {
                            freeInternal(ptr.child, allocator, @constCast(item));
                        }
                    }
                    allocator.free(value.*);
                },
                .one => {
                    freeInternal(ptr.child, allocator, @constCast(value.*));
                    allocator.destroy(value.*);
                },
                else => {},
            }
        },

        .@"struct" => |s| {
            inline for (s.fields) |field| {
                if (comptime field.default_value_ptr) |default_ptr| {
                    const default_val: *const field.type = @ptrCast(@alignCast(default_ptr));
                    if (!usesOnlyDefaultStorage(field.type, @field(value.*, field.name), default_val.*)) freeInternal(field.type, allocator, &@field(value.*, field.name));
                } else freeInternal(field.type, allocator, &@field(value.*, field.name));
            }
        },

        .optional => |opt| {
            if (value.*) |*v| {
                freeInternal(opt.child, allocator, v);
            }
        },

        .@"union" => |u| {
            if (u.tag_type) |_| {
                inline for (u.fields) |field| {
                    if (std.mem.eql(u8, @tagName(value.*), field.name)) {
                        if (field.type != void) {
                            freeInternal(field.type, allocator, &@field(value.*, field.name));
                        }
                    }
                }
            }
        },

        .array => |arr| {
            if (arr.child != u8) {
                for (&value.*) |*item| {
                    freeInternal(arr.child, allocator, item);
                }
            }
        },

        else => {
            // Primitives don't need freeing
        },
    }
}

// ============================================================================
// Tests
// ============================================================================

test "unmarshal bool" {
    const t = try unmarshal(bool, std.testing.allocator, "true");
    try std.testing.expect(t == true);

    const f = try unmarshal(bool, std.testing.allocator, "false");
    try std.testing.expect(f == false);
}

test "unmarshal integers" {
    const i = try unmarshal(i32, std.testing.allocator, "42");
    try std.testing.expectEqual(@as(i32, 42), i);

    const neg = try unmarshal(i32, std.testing.allocator, "-123");
    try std.testing.expectEqual(@as(i32, -123), neg);

    const big = try unmarshal(u64, std.testing.allocator, "18446744073709551615");
    try std.testing.expectEqual(@as(u64, 18446744073709551615), big);
}

test "unmarshal floats" {
    const f = try unmarshal(f64, std.testing.allocator, "3.14");
    try std.testing.expect(@abs(f - 3.14) < 0.001);
}

test "unmarshal string" {
    const s = try unmarshal([]const u8, std.testing.allocator, "\"hello\"");
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("hello", s);
}

test "unmarshal optional" {
    const some = try unmarshal(?i32, std.testing.allocator, "42");
    try std.testing.expectEqual(@as(?i32, 42), some);

    const none = try unmarshal(?i32, std.testing.allocator, "null");
    try std.testing.expectEqual(@as(?i32, null), none);
}

test "unmarshal array" {
    const arr = try unmarshal([]i32, std.testing.allocator, "[1, 2, 3]");
    defer std.testing.allocator.free(arr);
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expectEqual(@as(i32, 1), arr[0]);
    try std.testing.expectEqual(@as(i32, 2), arr[1]);
    try std.testing.expectEqual(@as(i32, 3), arr[2]);
}

test "unmarshal fixed array" {
    const arr = try unmarshal([3]i32, std.testing.allocator, "[1, 2, 3]");
    try std.testing.expectEqual(@as(i32, 1), arr[0]);
    try std.testing.expectEqual(@as(i32, 2), arr[1]);
    try std.testing.expectEqual(@as(i32, 3), arr[2]);
}

test "unmarshal struct" {
    const Point = struct { x: i32, y: i32 };
    const p = try unmarshal(Point, std.testing.allocator, "{\"x\": 10, \"y\": 20}");
    try std.testing.expectEqual(@as(i32, 10), p.x);
    try std.testing.expectEqual(@as(i32, 20), p.y);
}

test "unmarshal struct with optional field" {
    const Person = struct {
        name: []const u8,
        age: ?i32 = null,
    };

    const p = try unmarshal(Person, std.testing.allocator, "{\"name\": \"Alice\"}");
    defer std.testing.allocator.free(p.name);
    try std.testing.expectEqualStrings("Alice", p.name);
    try std.testing.expectEqual(@as(?i32, null), p.age);
}

test "unmarshal struct with default value" {
    const Config = struct {
        name: []const u8,
        timeout: i32 = 30,
    };

    const c = try unmarshal(Config, std.testing.allocator, "{\"name\": \"test\"}");
    defer std.testing.allocator.free(c.name);
    try std.testing.expectEqualStrings("test", c.name);
    try std.testing.expectEqual(@as(i32, 30), c.timeout);
}

test "unmarshal enum" {
    const Color = enum { red, green, blue };

    const c = try unmarshal(Color, std.testing.allocator, "\"green\"");
    try std.testing.expectEqual(Color.green, c);
}

test "unmarshal tagged union" {
    const Shape = union(enum) {
        circle: f32,
        point: void,
    };

    const circle = try unmarshal(Shape, std.testing.allocator, "{\"circle\": 5.0}");
    try std.testing.expect(circle == .circle);
    try std.testing.expect(@abs(circle.circle - 5.0) < 0.001);

    const point = try unmarshal(Shape, std.testing.allocator, "{\"point\": null}");
    try std.testing.expect(point == .point);
}

test "unmarshal with custom field name" {
    const Person = struct {
        first_name: []const u8,
        last_name: []const u8,

        pub const json_config = .{
            .first_name = FieldConfig{ .name = "firstName" },
            .last_name = FieldConfig{ .name = "lastName" },
        };
    };

    const p = try unmarshal(Person, std.testing.allocator, "{\"firstName\": \"John\", \"lastName\": \"Doe\"}");
    defer {
        std.testing.allocator.free(p.first_name);
        std.testing.allocator.free(p.last_name);
    }
    try std.testing.expectEqualStrings("John", p.first_name);
    try std.testing.expectEqualStrings("Doe", p.last_name);
}

test "unmarshal nested struct" {
    const Inner = struct { value: i32 };
    const Outer = struct {
        name: []const u8,
        inner: Inner,
    };

    const o = try unmarshal(Outer, std.testing.allocator, "{\"name\": \"test\", \"inner\": {\"value\": 42}}");
    defer std.testing.allocator.free(o.name);
    try std.testing.expectEqualStrings("test", o.name);
    try std.testing.expectEqual(@as(i32, 42), o.inner.value);
}

test "unmarshal array of strings" {
    const arr = try unmarshal([][]const u8, std.testing.allocator, "[\"hello\", \"world\"]");
    defer {
        for (arr) |s| std.testing.allocator.free(s);
        std.testing.allocator.free(arr);
    }
    try std.testing.expectEqual(@as(usize, 2), arr.len);
    try std.testing.expectEqualStrings("hello", arr[0]);
    try std.testing.expectEqualStrings("world", arr[1]);
}

test "free nested struct" {
    const Inner = struct { name: []const u8 };
    const Outer = struct {
        inner: Inner,
        items: [][]const u8,
    };

    var o = try unmarshal(Outer, std.testing.allocator,
        \\{"inner": {"name": "test"}, "items": ["a", "b"]}
    );
    free(Outer, std.testing.allocator, &o);
}

test "unmarshal with skip field" {
    const Config = struct {
        name: []const u8,
        internal_id: u64 = 0,

        pub const json_config = .{
            .internal_id = FieldConfig{ .skip = true },
        };
    };

    // Should work even though internal_id is in JSON
    const c = try unmarshal(Config, std.testing.allocator, "{\"name\": \"test\", \"internal_id\": 999}");
    defer std.testing.allocator.free(c.name);
    try std.testing.expectEqualStrings("test", c.name);
    // internal_id should be default (0), not 999
    try std.testing.expectEqual(@as(u64, 0), c.internal_id);
}

test "unmarshalWithInfo returns detailed error for type mismatch" {
    const Simple = struct { value: i32 };

    const result = unmarshalWithInfo(Simple, std.testing.allocator, "{\"value\": \"not a number\"}");
    switch (result) {
        .ok => try std.testing.expect(false), // Should be error
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("/value", err.path);
            try std.testing.expect(err.kind == .type_mismatch);
            try std.testing.expect(err.expected != null);
            try std.testing.expect(err.found != null);
        },
    }
}

test "unmarshalWithInfo returns path for nested error" {
    const Inner = struct { count: u32 };
    const Outer = struct { inner: Inner };

    const result = unmarshalWithInfo(Outer, std.testing.allocator, "{\"inner\": {\"count\": \"bad\"}}");
    switch (result) {
        .ok => try std.testing.expect(false),
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("/inner/count", err.path);
            try std.testing.expect(err.kind == .type_mismatch);
        },
    }
}

test "unmarshalWithInfo returns path for array element error" {
    // Use fixed-size array to avoid partial slice allocation issues
    const result = unmarshalWithInfo([4]i32, std.testing.allocator, "[1, 2, \"three\", 4]");
    switch (result) {
        .ok => try std.testing.expect(false),
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("/2", err.path);
            try std.testing.expect(err.kind == .type_mismatch);
        },
    }
}

test "unmarshalWithInfo returns error for missing required field" {
    // Use simple types to avoid partial allocation issues
    const Required = struct { id: u32, age: u32 };

    const result = unmarshalWithInfo(Required, std.testing.allocator, "{\"id\": 1}");
    switch (result) {
        .ok => try std.testing.expect(false),
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expect(err.kind == .missing_field);
            // Path should point to the struct (empty path is not allocated)
            try std.testing.expectEqualStrings("", err.path);
        },
    }
}

test "unmarshalWithInfo success returns ok variant" {
    const Simple = struct { value: i32 };

    const result = unmarshalWithInfo(Simple, std.testing.allocator, "{\"value\": 42}");
    switch (result) {
        .ok => |v| try std.testing.expectEqual(@as(i32, 42), v.value),
        .err => try std.testing.expect(false),
    }
}

test "NASR-004: WithInfo single-pointer pointee failure does not leak" {
    // Unmarshaling into a `*struct{...}` where the pointee fails (field type
    // mismatch) via the detailed-error/WithInfo entry point must return `.err`
    // with no leak. The `.one` branch allocates the pointee before recursing;
    // on the recursion returning `.err` it must free that allocation. Running
    // under std.testing.allocator turns any leak into a test failure.
    const Inner = struct { value: i32 };

    var err = json.ParseError.init();
    var doc = try json.parse(std.testing.allocator, "{\"value\": \"not a number\"}", .{}, &err);
    defer doc.deinit();

    const result = fromValueWithInfo(*Inner, std.testing.allocator, doc.root, .{});
    switch (result) {
        .ok => try std.testing.expect(false), // Should be error
        .err => |info| {
            defer info.deinit(std.testing.allocator);
            try std.testing.expect(info.kind == .type_mismatch);
        },
    }
}

test "UnmarshalErrorInfo format" {
    const err = UnmarshalErrorInfo{
        .path = "/users/0/email",
        .kind = .type_mismatch,
        .expected = "string",
        .found = "number",
        .message = "Type mismatch",
    };

    const formatted = try err.format(std.testing.allocator);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("Type mismatch at /users/0/email: expected string, found number", formatted);
}

test "unmarshal with hex binary format" {
    const Data = struct { data: []const u8 };

    var members = [_]json.Member{.{ .k = "data", .v = .{ .str = "deadbeef" } }};
    const result = try fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .default_binary_format = .hex });
    defer std.testing.allocator.free(result.data);

    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF }, result.data);
}

test "unmarshal with base64 binary format" {
    const Data = struct { data: []const u8 };

    var members = [_]json.Member{.{ .k = "data", .v = .{ .str = "SGVsbG8sIFdvcmxkIQ==" } }};
    const result = try fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .default_binary_format = .base64 });
    defer std.testing.allocator.free(result.data);

    try std.testing.expectEqualStrings("Hello, World!", result.data);
}

test "unmarshal inline struct fields" {
    const Metadata = struct {
        created_at: i64,
        updated_at: i64,
    };

    const User = struct {
        id: u64,
        name: []const u8,
        metadata: Metadata,

        pub const json_config = .{
            .metadata = FieldConfig{ .@"inline" = true },
        };
    };

    // JSON with flattened fields
    const input =
        \\{"id":1,"name":"Alice","created_at":123,"updated_at":456}
    ;

    const result = try unmarshal(User, std.testing.allocator, input);
    defer std.testing.allocator.free(result.name);

    try std.testing.expectEqual(@as(u64, 1), result.id);
    try std.testing.expectEqualStrings("Alice", result.name);
    try std.testing.expectEqual(@as(i64, 123), result.metadata.created_at);
    try std.testing.expectEqual(@as(i64, 456), result.metadata.updated_at);
}

test "unmarshal inline optional struct fields" {
    const Extra = struct {
        version: u32,
    };

    const Config = struct {
        name: []const u8,
        extra: ?Extra = null,

        pub const json_config = .{
            .extra = FieldConfig{ .@"inline" = true },
        };
    };

    // With inline field present
    const input1 =
        \\{"name":"test","version":42}
    ;

    const result1 = try unmarshal(Config, std.testing.allocator, input1);
    defer std.testing.allocator.free(result1.name);

    try std.testing.expectEqualStrings("test", result1.name);
    try std.testing.expect(result1.extra != null);
    try std.testing.expectEqual(@as(u32, 42), result1.extra.?.version);

    // Without inline field
    const input2 =
        \\{"name":"test2"}
    ;

    const result2 = try unmarshal(Config, std.testing.allocator, input2);
    defer std.testing.allocator.free(result2.name);

    try std.testing.expectEqualStrings("test2", result2.name);
    try std.testing.expect(result2.extra == null);
}

test "inline struct round-trip" {
    const json_mod = @import("json.zig");

    const Inner = struct {
        x: i32,
        y: i32,
    };

    const Outer = struct {
        id: u32,
        pos: Inner,

        pub const json_config = .{
            .pos = FieldConfig{ .@"inline" = true },
        };
    };

    const original = Outer{
        .id = 100,
        .pos = .{ .x = 10, .y = 20 },
    };

    // Encode
    const encoded = try json_mod.encode(std.testing.allocator, original, .{});
    defer std.testing.allocator.free(encoded);

    // Verify flattened
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"pos\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"x\":10") != null);

    // Decode
    const decoded = try unmarshal(Outer, std.testing.allocator, encoded);

    try std.testing.expectEqual(@as(u32, 100), decoded.id);
    try std.testing.expectEqual(@as(i32, 10), decoded.pos.x);
    try std.testing.expectEqual(@as(i32, 20), decoded.pos.y);
}

test "unmarshal with unknown member capture" {
    const Config = struct {
        name: []const u8,
        version: u32,
        extra: []Member,

        pub const json_config = .{
            .extra = FieldConfig{ .unknown = true },
        };
    };

    const input =
        \\{"name":"app","version":1,"foo":"bar","debug":true}
    ;

    const result = try unmarshal(Config, std.testing.allocator, input);
    defer {
        std.testing.allocator.free(result.name);
        // Free the cloned Member contents
        for (result.extra) |m| {
            std.testing.allocator.free(m.k);
            value_mod.free(std.testing.allocator, m.v);
        }
        std.testing.allocator.free(result.extra);
    }

    try std.testing.expectEqualStrings("app", result.name);
    try std.testing.expectEqual(@as(u32, 1), result.version);
    try std.testing.expectEqual(@as(usize, 2), result.extra.len);

    // Check that foo and debug were captured
    var found_foo = false;
    var found_debug = false;
    for (result.extra) |m| {
        if (std.mem.eql(u8, m.k, "foo")) {
            try std.testing.expectEqualStrings("bar", m.v.str);
            found_foo = true;
        }
        if (std.mem.eql(u8, m.k, "debug")) {
            try std.testing.expect(m.v.bool == true);
            found_debug = true;
        }
    }
    try std.testing.expect(found_foo);
    try std.testing.expect(found_debug);
}

test "unmarshal with optional unknown member capture" {
    const Config = struct {
        name: []const u8,
        extra: ?[]Member = null,

        pub const json_config = .{
            .extra = FieldConfig{ .unknown = true },
        };
    };

    // With unknown fields
    const input1 =
        \\{"name":"test","key":42}
    ;

    const result1 = try unmarshal(Config, std.testing.allocator, input1);
    defer {
        std.testing.allocator.free(result1.name);
        if (result1.extra) |e| {
            for (e) |m| {
                std.testing.allocator.free(m.k);
                value_mod.free(std.testing.allocator, m.v);
            }
            std.testing.allocator.free(e);
        }
    }

    try std.testing.expect(result1.extra != null);
    try std.testing.expectEqual(@as(usize, 1), result1.extra.?.len);

    // Without unknown fields
    const input2 =
        \\{"name":"test2"}
    ;

    const result2 = try unmarshal(Config, std.testing.allocator, input2);
    defer std.testing.allocator.free(result2.name);

    try std.testing.expect(result2.extra == null);
}

test "unknown member capture round-trip" {
    const json_mod = @import("json.zig");

    const Config = struct {
        name: []const u8,
        extra: []Member,

        pub const json_config = .{
            .extra = FieldConfig{ .unknown = true },
        };
    };

    // Start with JSON that has unknown fields
    const input =
        \\{"name":"app","foo":"bar","count":123}
    ;

    // Decode
    const decoded = try unmarshal(Config, std.testing.allocator, input);
    defer {
        std.testing.allocator.free(decoded.name);
        for (decoded.extra) |m| {
            std.testing.allocator.free(m.k);
            value_mod.free(std.testing.allocator, m.v);
        }
        std.testing.allocator.free(decoded.extra);
    }

    // Re-encode
    const encoded = try json_mod.encode(std.testing.allocator, decoded, .{});
    defer std.testing.allocator.free(encoded);

    // Should have all the original fields
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"name\":\"app\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"foo\":\"bar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"count\":123") != null);
}

test "unmarshal NaN with allow_nan_infinity" {
    const Data = struct { value: f64 };

    // Create a Value with "NaN" string
    var members = [_]json.Member{.{ .k = "value", .v = .{ .str = "NaN" } }};
    const result = try fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .allow_nan_infinity = true });

    try std.testing.expect(std.math.isNan(result.value));
}

test "unmarshal Infinity with allow_nan_infinity" {
    const Data = struct { pos_inf: f64, neg_inf: f64 };

    var members = [_]json.Member{
        .{ .k = "pos_inf", .v = .{ .str = "Infinity" } },
        .{ .k = "neg_inf", .v = .{ .str = "-Infinity" } },
    };
    const result = try fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .allow_nan_infinity = true });

    try std.testing.expect(std.math.isPositiveInf(result.pos_inf));
    try std.testing.expect(std.math.isNegativeInf(result.neg_inf));
}

test "NaN/Infinity round-trip" {
    const json_mod = @import("json.zig");

    const Data = struct { nan: f64, inf: f64, neg_inf: f64 };

    const original = Data{
        .nan = std.math.nan(f64),
        .inf = std.math.inf(f64),
        .neg_inf = -std.math.inf(f64),
    };

    // Encode with allow_nan_infinity
    const encoded = try json_mod.encode(std.testing.allocator, original, .{ .allow_nan_infinity = true });
    defer std.testing.allocator.free(encoded);

    // Parse and unmarshal with allow_nan_infinity
    var err = json.ParseError.init();
    var doc = try json.parse(std.testing.allocator, encoded, .{}, &err);
    defer doc.deinit();

    const decoded = try fromValueWithOptions(Data, std.testing.allocator, doc.root, .{ .allow_nan_infinity = true });

    try std.testing.expect(std.math.isNan(decoded.nan));
    try std.testing.expect(std.math.isPositiveInf(decoded.inf));
    try std.testing.expect(std.math.isNegativeInf(decoded.neg_inf));
}

test "unmarshal with case-insensitive field matching" {
    const Data = struct { firstName: []const u8, lastName: []const u8 };

    // JSON with different casing
    var members = [_]json.Member{
        .{ .k = "FIRSTNAME", .v = .{ .str = "John" } },
        .{ .k = "lastname", .v = .{ .str = "Doe" } },
    };
    const result = try fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .match_case_insensitive = true });
    defer {
        std.testing.allocator.free(result.firstName);
        std.testing.allocator.free(result.lastName);
    }

    try std.testing.expectEqualStrings("John", result.firstName);
    try std.testing.expectEqualStrings("Doe", result.lastName);
}

test "unmarshal case-sensitive by default" {
    const Data = struct { name: []const u8, value: i32 = 0 };

    // JSON with different casing should fail to match (missing field error)
    var members = [_]json.Member{
        .{ .k = "NAME", .v = .{ .str = "test" } },
    };
    const result = fromValueWithOptions(Data, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .match_case_insensitive = false });

    // Should fail due to missing required field 'name'
    try std.testing.expectError(error.MissingField, result);
}

test "case-insensitive matching with json_config custom names" {
    const Person = struct {
        first_name: []const u8,
        last_name: []const u8,

        pub const json_config = .{
            .first_name = FieldConfig{ .name = "firstName" },
            .last_name = FieldConfig{ .name = "lastName" },
        };
    };

    // JSON with mixed casing of the custom names
    var members = [_]json.Member{
        .{ .k = "FIRSTNAME", .v = .{ .str = "Alice" } },
        .{ .k = "LastName", .v = .{ .str = "Smith" } },
    };
    const result = try fromValueWithOptions(Person, std.testing.allocator, json.Value{
        .obj = &members,
    }, .{ .match_case_insensitive = true });
    defer {
        std.testing.allocator.free(result.first_name);
        std.testing.allocator.free(result.last_name);
    }

    try std.testing.expectEqualStrings("Alice", result.first_name);
    try std.testing.expectEqualStrings("Smith", result.last_name);
}

test "unmarshal with StringHashMap unknown capture" {
    const Config = struct {
        name: []const u8,
        extra: std.StringHashMap(Value),

        pub const json_config = .{
            .extra = FieldConfig{ .unknown = true },
        };
    };

    const input =
        \\{"name":"app","foo":"bar","count":42}
    ;

    var err = json.ParseError.init();
    var doc = try json.parse(std.testing.allocator, input, .{}, &err);
    defer doc.deinit();

    const result = try fromValueWithOptions(Config, std.testing.allocator, doc.root, .{});
    defer {
        std.testing.allocator.free(result.name);
        // Need to free the cloned values in the map
        var it = result.extra.iterator();
        while (it.next()) |entry| {
            std.testing.allocator.free(entry.key_ptr.*);
            value_mod.free(std.testing.allocator, entry.value_ptr.*);
        }
        var extra_copy = result.extra;
        extra_copy.deinit();
    }

    try std.testing.expectEqualStrings("app", result.name);
    try std.testing.expect(result.extra.count() == 2);
    try std.testing.expect(result.extra.get("foo") != null);
    try std.testing.expect(result.extra.get("count") != null);
}

// ASR-011: error paths must not leak partially-built results.
// These tests run under std.testing.allocator (leak-detecting) and deliberately
// exercise OWNED memory (strings / slices) so that a failure after earlier fields
// or elements succeeded would leak the already-populated prefix without the fix.

test "ASR-011 struct: later field error frees earlier owned string field" {
    // `name` (an owned []const u8) unmarshals first and succeeds; `age` then fails
    // with a TypeMismatch. Without the errdefer free of populated fields, `name`
    // leaks. With the fix, the error is returned and nothing leaks.
    const Person = struct {
        name: []const u8,
        age: i32,
    };

    const result = unmarshal(Person, std.testing.allocator, "{\"name\": \"Alice\", \"age\": \"not a number\"}");
    try std.testing.expectError(error.TypeMismatch, result);
}

test "ASR-011 struct: later field error frees earlier owned slice field" {
    // `tags` (an owned [][]const u8) succeeds first; `count` then overflows.
    const Record = struct {
        tags: [][]const u8,
        count: u8,
    };

    const result = unmarshal(Record, std.testing.allocator, "{\"tags\": [\"a\", \"bb\", \"ccc\"], \"count\": 99999}");
    try std.testing.expectError(error.IntegerOverflow, result);
}

test "ASR-011 struct: inline-field owned memory freed when sibling field fails" {
    // An inline struct field holds an owned string; populate it, then fail a later
    // regular field. The inline field's owned memory must be freed (it is tracked
    // as owned from initialization).
    const Meta = struct {
        label: []const u8,
    };
    const Doc = struct {
        meta: Meta,
        version: i32,

        pub const json_config = .{
            .meta = FieldConfig{ .@"inline" = true },
        };
    };

    const input =
        \\{"label":"hello","version":"oops"}
    ;
    const result = unmarshal(Doc, std.testing.allocator, input);
    try std.testing.expectError(error.TypeMismatch, result);
}

test "ASR-011 struct: missing required field frees earlier owned fields" {
    // `a` and `b` are owned strings that unmarshal successfully, then required
    // field `c` is missing -> error.MissingField. Earlier owned fields must be freed.
    const Required = struct {
        a: []const u8,
        b: []const u8,
        c: []const u8,
    };

    const result = unmarshal(Required, std.testing.allocator, "{\"a\": \"x\", \"b\": \"y\"}");
    try std.testing.expectError(error.MissingField, result);
}

test "ASR-011 slice: element error frees already-built owned elements" {
    // A slice of owned strings: elements 0..N-1 succeed, element N is not a string.
    const result = unmarshal([][]const u8, std.testing.allocator, "[\"one\", \"two\", 3]");
    try std.testing.expectError(error.TypeMismatch, result);
}

test "ASR-011 slice of structs: element error frees built structs and spine" {
    // Slice of structs each holding an owned string. The third element fails on its
    // `age` field after its own `name` string was already duped, and after elements
    // 0..1 were fully built. All owned memory must be freed.
    const Person = struct {
        name: []const u8,
        age: i32,
    };

    const input =
        \\[{"name":"a","age":1},{"name":"b","age":2},{"name":"c","age":"oops"}]
    ;
    const result = unmarshal([]Person, std.testing.allocator, input);
    try std.testing.expectError(error.TypeMismatch, result);
}

test "ASR-011 fixed array: element error frees already-built owned elements" {
    // Fixed-size array of owned strings; last element is not a string.
    const result = unmarshal([3][]const u8, std.testing.allocator, "[\"one\", \"two\", 3]");
    try std.testing.expectError(error.TypeMismatch, result);
}

test "ASR-011 WithPath struct: later field error frees earlier owned string field" {
    // Same as the struct case but through the path-tracking dispatch tree.
    const Person = struct {
        name: []const u8,
        age: i32,
    };

    const result = unmarshalWithInfo(Person, std.testing.allocator, "{\"name\": \"Alice\", \"age\": \"not a number\"}");
    switch (result) {
        .ok => try std.testing.expect(false),
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expect(err.kind == .type_mismatch);
            try std.testing.expectEqualStrings("/age", err.path);
        },
    }
}

test "ASR-011 WithPath slice of structs: element error frees built structs and spine" {
    const Person = struct {
        name: []const u8,
        age: i32,
    };

    const input =
        \\[{"name":"a","age":1},{"name":"b","age":2},{"name":"c","age":"oops"}]
    ;
    const result = unmarshalWithInfo([]Person, std.testing.allocator, input);
    switch (result) {
        .ok => try std.testing.expect(false),
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expect(err.kind == .type_mismatch);
            try std.testing.expectEqualStrings("/2/age", err.path);
        },
    }
}

test "ASR-011 depth bound: deeply nested caller-built unknown-capture tree is bounded" {
    // The only runtime-data-driven (rather than comptime-type-driven) recursion
    // reachable through the public API is the unknown-field deep clone
    // (cloneValue / freeClonedValue). A caller can hand-build a Value tree deeper
    // than the parser's 256 cap and feed it to a struct with an `unknown` field.
    // Without a depth bound this overflows the stack; with the bound it returns a
    // clean error and leaks nothing.
    const allocator = std.testing.allocator;

    const Config = struct {
        name: []const u8,
        extra: []Member,

        pub const json_config = .{
            .extra = FieldConfig{ .unknown = true },
        };
    };

    // Build a deeply nested array Value: [[[ ... ]]] far deeper than 256.
    const total_depth: usize = 4000;
    var inner: Value = .{ .arr = &[_]Value{} };
    var spines: std.ArrayList([]Value) = .empty;
    defer {
        // Free every array spine we allocated (inner-most slice is the static empty).
        for (spines.items) |s| allocator.free(s);
        spines.deinit(allocator);
    }
    var d: usize = 0;
    while (d < total_depth) : (d += 1) {
        const layer = try allocator.alloc(Value, 1);
        layer[0] = inner;
        try spines.append(allocator, layer);
        inner = .{ .arr = layer };
    }

    // Object with a known field and one deeply-nested unknown field.
    var members = [_]Member{
        .{ .k = "name", .v = .{ .str = "app" } },
        .{ .k = "deep", .v = inner },
    };
    const value: Value = .{ .obj = &members };

    const result = fromValue(Config, allocator, value);
    try std.testing.expectError(error.JsonParse, result);
}

test "NEW-002: out-of-range number for exhaustive enum returns error (top level)" {
    const Color = enum(u8) { red = 0, green = 1, blue = 2 };

    // 200 fits in the u8 tag type but is not a valid tag -> must error, not abort.
    try std.testing.expectError(
        error.InvalidFormat,
        unmarshal(Color, std.testing.allocator, "200"),
    );
}

test "NEW-002: out-of-range number for exhaustive enum struct field returns error" {
    const Color = enum(u8) { red = 0, green = 1, blue = 2 };
    const Wrapper = struct { color: Color };

    try std.testing.expectError(
        error.InvalidFormat,
        unmarshal(Wrapper, std.testing.allocator, "{\"color\": 200}"),
    );
}

test "NEW-002: out-of-range number for exhaustive enum returns .err via WithInfo" {
    const Color = enum(u8) { red = 0, green = 1, blue = 2 };

    const result = unmarshalWithInfo(Color, std.testing.allocator, "200");
    switch (result) {
        .ok => try std.testing.expect(false), // Should be error, not abort
        .err => |err| {
            defer err.deinit(std.testing.allocator);
            try std.testing.expect(err.kind == .invalid_format);
        },
    }
}

test "NEW-002: valid numeric tag still succeeds" {
    const Color = enum(u8) { red = 0, green = 1, blue = 2 };

    const c = try unmarshal(Color, std.testing.allocator, "1");
    try std.testing.expectEqual(Color.green, c);
}

test "NEW-002: valid string variant still succeeds" {
    const Color = enum(u8) { red = 0, green = 1, blue = 2 };

    const c = try unmarshal(Color, std.testing.allocator, "\"blue\"");
    try std.testing.expectEqual(Color.blue, c);
}

test "NEW-002: non-exhaustive enum accepts in-range int" {
    const Flags = enum(u8) { a = 0, _ };

    // Any in-range integer is a valid value for a non-exhaustive enum.
    const f = try unmarshal(Flags, std.testing.allocator, "5");
    try std.testing.expectEqual(@as(Flags, @enumFromInt(5)), f);
}

// SONNY-2443: freeInternal takes `*T`, but it reached the elements of a
// `[]const T` field (and the pointee of a `*const T` field) as `*const T`. So
// typed unmarshal of any struct with a []const []const u8, []const SomeStruct
// or *const SomeStruct field did not compile: json.free and the ASR-011
// cleanup (freePopulatedFields) both instantiate freeInternal for every field,
// so even an arena-owned unmarshal failed. These run under the leak-checking
// testing allocator: json.free must release everything on success, and the
// error paths must release the already-populated []const and *const fields.
const ConstRule = struct {
    id: []const u8,
    tags: []const []const u8,
};

const ConstPolicy = struct {
    name: []const u8,
    scopes: []const []const u8,
    rules: []const ConstRule,
    owner: *const ConstRule,
    version: u32,
};

test "SONNY-2443: unmarshal and free []const slices and *const pointers" {
    const a = std.testing.allocator;
    const input =
        \\{"name":"p","scopes":["read","write"],
        \\ "rules":[{"id":"r1","tags":["x"]},{"id":"r2","tags":[]}],
        \\ "owner":{"id":"o","tags":["y","z"]},"version":3}
    ;

    var p = try unmarshal(ConstPolicy, a, input);
    defer free(ConstPolicy, a, &p);
    try std.testing.expectEqualStrings("write", p.scopes[1]);
    try std.testing.expectEqual(@as(usize, 2), p.rules.len);
    try std.testing.expectEqualStrings("x", p.rules[0].tags[0]);
    try std.testing.expectEqual(@as(usize, 0), p.rules[1].tags.len);
    try std.testing.expectEqualStrings("z", p.owner.tags[1]);
    try std.testing.expectEqual(@as(u32, 3), p.version);

    switch (unmarshalWithInfo(ConstPolicy, a, input)) {
        .ok => |ok| {
            var q = ok;
            defer free(ConstPolicy, a, &q);
            try std.testing.expectEqualStrings("o", q.owner.id);
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "SONNY-2443: failures free the []const and *const fields already built (ASR-011)" {
    const a = std.testing.allocator;
    // A later field fails after every []const and *const field was populated.
    const late_field =
        \\{"name":"p","scopes":["read"],"rules":[{"id":"r1","tags":["x"]}],
        \\ "owner":{"id":"o","tags":["y"]},"version":"three"}
    ;
    // An element of a []const slice fails after an earlier element was built.
    const late_element =
        \\{"name":"p","scopes":["read"],"rules":[{"id":"r1","tags":["x"]},{"id":"r2","tags":["y",2]}],
        \\ "owner":{"id":"o","tags":[]},"version":1}
    ;

    try std.testing.expectError(error.TypeMismatch, unmarshal(ConstPolicy, a, late_field));
    try std.testing.expectError(error.TypeMismatch, unmarshal(ConstPolicy, a, late_element));

    const cases = [_]struct { input: []const u8, path: []const u8 }{
        .{ .input = late_field, .path = "/version" },
        .{ .input = late_element, .path = "/rules/1/tags/1" },
    };
    for (cases) |case| {
        switch (unmarshalWithInfo(ConstPolicy, a, case.input)) {
            .ok => return error.TestUnexpectedResult,
            .err => |err| {
                defer err.deinit(a);
                try std.testing.expect(err.kind == .type_mismatch);
                try std.testing.expectEqualStrings(case.path, err.path);
            },
        }
    }
}

test "SONNY-2449: static and supplied equal defaults have distinct ownership" {
    const T = struct { name: []const u8 = "dflt", list: []const []const u8 = &.{ "a", "b" } };
    for ([_][]const u8{ "{}", "{\"name\":\"dflt\",\"list\":[\"a\",\"b\"]}" }) |input| {
        var got = try unmarshal(T, std.testing.allocator, input);
        defer free(T, std.testing.allocator, &got);
        try std.testing.expectEqualStrings("dflt", got.name);
        try std.testing.expectEqualStrings("b", got.list[1]);
    }
}
test "SONNY-2449: allocator failures are distinct from invalid input" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const a = fail.allocator();
    try std.testing.expectError(error.OutOfMemory, unmarshal([]const u8, a, "\"ok\""));
    try std.testing.expectError(error.OutOfMemory, fromValue([]const u8, a, .{ .str = "ok" }));
    try std.testing.expectEqual(UnmarshalErrorKind.out_of_memory, unmarshalWithInfo([]const u8, a, "\"ok\"").err.kind);
}

test "SONNY-2449: nested defaults borrow their pointer fields" {
    const Nested = struct { label: []const u8, count: u32 };
    const Choice = union(enum) { text: []const u8, number: u32 };
    const T = struct {
        child: ?Nested = .{ .label = "label", .count = 4 },
        items: [2][]const u8 = .{ "a", "b" },
        choice: Choice = .{ .text = "tag" },
        ptr: ?*const u32 = &@as(u32, 7),
    };
    for ([_][]const u8{
        "{}",
        "{\"child\":{\"label\":\"label\",\"count\":4},\"items\":[\"a\",\"b\"],\"choice\":{\"text\":\"tag\"},\"ptr\":7}",
    }) |input| {
        var got = try unmarshal(T, std.testing.allocator, input);
        defer free(T, std.testing.allocator, &got);
        try std.testing.expectEqualStrings("label", got.child.?.label);
        try std.testing.expectEqualStrings("b", got.items[1]);
        try std.testing.expectEqualStrings("tag", got.choice.text);
        try std.testing.expectEqual(7, got.ptr.?.*);
    }
}

test "SONNY-2449: custom unmarshaler allocation failure keeps its error kind" {
    const Custom = struct {
        pub fn jsonUnmarshal(_: std.mem.Allocator, _: Value) error{OutOfMemory}!@This() {
            return error.OutOfMemory;
        }
    };
    const a = std.testing.allocator;
    try std.testing.expectError(error.OutOfMemory, unmarshal(Custom, a, "null"));
    try std.testing.expectEqual(UnmarshalErrorKind.out_of_memory, unmarshalWithInfo(Custom, a, "null").err.kind);
}

test "SONNY-2449: numeric decoding preserves every parser allocation failure" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator, detailed: bool) !void {
            const input = "0." ++ "123456789" ** 32;
            if (!detailed) {
                _ = try unmarshal(f64, allocator, input);
                return;
            }
            switch (unmarshalWithInfo(f64, allocator, input)) {
                .ok => {},
                .err => |err| {
                    try std.testing.expectEqual(UnmarshalErrorKind.out_of_memory, err.kind);
                    return error.OutOfMemory;
                },
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{true});
}

test "a field of type Value takes any JSON value" {
    const allocator = std.testing.allocator;
    const Holder = struct { v: Value };
    for ([_][]const u8{
        "{\"v\":\"hello\"}",                                                            "{\"v\":null}", "{\"v\":[1,{\"a\":-1.50}]}",
        "{\"v\":{\"num\":{\"lexeme\":\"1\",\"sign\":1,\"digits\":\"1\",\"exp10\":0}}}",
    }) |input| {
        errdefer std.debug.print("{s}\n", .{input});
        var holder = try unmarshal(Holder, allocator, input);
        defer free(Holder, allocator, &holder);
        const text = try json.stringify(allocator, holder.v);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(input["{\"v\":".len .. input.len - 1], text);

        var result = unmarshalWithInfo(Holder, allocator, input);
        try std.testing.expect(result == .ok);
        defer free(Holder, allocator, &result.ok);
        try std.testing.expect(result.ok.v.eql(holder.v));
    }
}

test "a field of type Number takes a number" {
    const allocator = std.testing.allocator;
    const Holder = struct { n: Number };
    var holder = try unmarshal(Holder, allocator, "{\"n\":12.50}");
    defer free(Holder, allocator, &holder);
    try std.testing.expectEqualStrings("12.50", holder.n.lexeme);
    try std.testing.expectError(error.TypeMismatch, unmarshal(Holder, allocator,
        \\{"n":{"lexeme":"1","sign":1,"digits":"1","exp10":0}}
    ));
}

test "found stays valid after the document is freed" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ union(enum) { a: u8, b: u8 }, "{\"no such variant\":1}", "no such variant" },
        .{ u8, "123456", "123456" },
        .{ enum { a, b }, "\"no such name\"", "no such name" },
        .{ struct { a: u8 = 0 }, "{\"no such field\":1}", "no such field" },
    };
    inline for (cases) |case| {
        const result = result: {
            var parse_error = json.ParseError.init();
            var doc = try json.parse(allocator, case[1], .{}, &parse_error);
            defer doc.deinit();
            break :result fromValueWithInfo(case[0], allocator, doc.root, .{ .ignore_unknown_fields = false });
        };
        const err = result.err;
        defer err.deinit(allocator);
        try std.testing.expectEqualStrings(case[2], err.found.?);
    }
}

/// The same through both ways of unmarshaling
fn expectUnmarshal(comptime T: type, expected: UnmarshalError!T, input: []const u8, opts: UnmarshalOptions) !void {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();
    var plain = fromValueWithOptions(T, allocator, doc.root, opts);
    defer if (plain) |*v| free(T, allocator, v) else |_| {};
    try std.testing.expectEqualDeep(expected, plain);

    var info = fromValueWithInfo(T, allocator, doc.root, opts);
    defer switch (info) {
        .ok => |*v| free(T, allocator, v),
        .err => |e| e.deinit(allocator),
    };
    if (expected) |v| {
        try std.testing.expect(info == .ok);
        try std.testing.expectEqualDeep(v, info.ok);
    } else |_| {
        try std.testing.expect(info == .err);
    }
}

test "inline fields have defaults and required members" {
    const Inner = struct { q: []const u8, k: u8 = 7 };
    const Outer = struct {
        const json_config = .{ .in = FieldConfig{ .@"inline" = true } };
        id: u8,
        in: Inner,
    };
    try expectUnmarshal(Outer, .{ .id = 1, .in = .{ .q = "x" } }, "{\"id\":1,\"q\":\"x\"}", .{});
    try expectUnmarshal(Outer, .{ .id = 1, .in = .{ .q = "x", .k = 9 } }, "{\"k\":9,\"id\":1,\"q\":\"x\"}", .{ .ignore_unknown_fields = false });
    try expectUnmarshal(Outer, error.MissingField, "{\"id\":1}", .{});
    try expectUnmarshal(Outer, error.MissingField, "{\"q\":\"x\"}", .{});
    try expectUnmarshal(Outer, error.UnknownField, "{\"id\":1,\"q\":\"x\",\"in\":1}", .{ .ignore_unknown_fields = false });

    const Optional = struct {
        const json_config = .{ .in = FieldConfig{ .@"inline" = true } };
        in: ?Inner,
    };
    try expectUnmarshal(Optional, .{ .in = null }, "{\"other\":1}", .{});
    try expectUnmarshal(Optional, .{ .in = .{ .q = "x" } }, "{\"q\":\"x\"}", .{});
    try expectUnmarshal(Optional, error.MissingField, "{\"k\":1}", .{});
}

test "the last of several matching members counts" {
    const Named = struct { name: []const u8 };
    try expectUnmarshal(Named, .{ .name = "c" }, "{\"name\":\"a\",\"NAME\":\"b\",\"Name\":\"c\"}", .{ .match_case_insensitive = true });
}

fn unmarshalUnknown(allocator: std.mem.Allocator, input: []const u8) !void {
    const List = struct {
        const json_config = .{ .extra = FieldConfig{ .unknown = true } };
        id: u8,
        extra: []Member,
    };
    var list = try unmarshal(List, allocator, input);
    for (list.extra) |m| value_mod.freeMember(allocator, m);
    allocator.free(list.extra);
    _ = &list;
}

test "collecting unknown members frees everything when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, unmarshalUnknown, .{"{\"a\":[1,\"b\"],\"id\":1,\"c\":{\"d\":null},\"e\":2}"});
}

fn unmarshalUnknownMap(allocator: std.mem.Allocator, input: []const u8) !void {
    const Map = struct {
        const json_config = .{ .extra = FieldConfig{ .unknown = true } };
        id: u8,
        extra: std.StringHashMap(Value),
    };
    var map = try unmarshal(Map, allocator, input);
    defer free(Map, allocator, &map);
    try std.testing.expectEqual(3, map.extra.count());
    try std.testing.expectEqualStrings("2", map.extra.get("e").?.num.lexeme);
}

test "unknown members in a map" {
    const allocator = std.testing.allocator;
    const input = "{\"a\":[1,\"b\"],\"id\":1,\"c\":{\"d\":null},\"e\":2}";
    try std.testing.checkAllAllocationFailures(allocator, unmarshalUnknownMap, .{input});

    const Both = struct {
        const json_config = .{ .extra = FieldConfig{ .unknown = true }, .more = FieldConfig{ .@"inline" = true } };
        const More = struct {
            const json_config = .{ .rest = FieldConfig{ .unknown = true } };
            a: []Value,
            level: enum { low, high } = .high,
            rest: ?[]Member,
        };
        id: u8,
        more: More,
        extra: ?std.StringHashMap(Value),
    };
    var both = unmarshalWithInfo(Both, allocator, input);
    try std.testing.expect(both == .ok);
    defer free(Both, allocator, &both.ok);
    try std.testing.expectEqual(2, both.ok.extra.?.count());
    try std.testing.expectEqual(2, both.ok.more.a.len);
    try std.testing.expectEqual(.high, both.ok.more.level);
    try std.testing.expectEqual(null, both.ok.more.rest);
}

test "errors free their texts" {
    const result = unmarshalWithInfo(enum { a }, std.testing.allocator, "\"b\"");
    defer result.err.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("b", result.err.found.?);
}

test "integers in any notation" {
    const allocator = std.testing.allocator;
    const good = .{
        .{ u8, "1.0", 1 },                                      .{ u8, "2.55e2", 255 },                                                      .{ u8, "0e999999999", 0 }, .{ u8, "-0", 0 },
        .{ i8, "-128", -128 },                                  .{ i8, "-1.28e2", -128 },                                                    .{ u3, "7", 7 },           .{ i64, "-9223372036854775808", std.math.minInt(i64) },
        .{ u64, "18446744073709551615", std.math.maxInt(u64) }, .{ u128, "340282366920938463463374607431768211455", std.math.maxInt(u128) },
    };
    inline for (good) |case| try std.testing.expectEqual(@as(case[0], case[2]), try unmarshal(case[0], allocator, case[1]));
    const bad = .{
        .{ u8, "256" }, .{ u8, "2.56e2" }, .{ u8, "-1" },          .{ i8, "128" },                   .{ i8, "-129" }, .{ u3, "8" },
        .{ u8, "1.5" }, .{ u8, "1e-1" },   .{ u8, "1e999999999" }, .{ u64, "18446744073709551616" },
    };
    inline for (bad) |case| try std.testing.expectError(error.IntegerOverflow, unmarshal(case[0], allocator, case[1]));
}

test "numbers that are too large for a float" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidFormat, unmarshal(f64, allocator, "1e999"));
    try std.testing.expectError(error.InvalidFormat, unmarshal(f64, allocator, "-1e999"));
    try std.testing.expectError(error.InvalidFormat, unmarshal(f32, allocator, "1e39"));
    try std.testing.expectEqual(std.math.floatMax(f64), try unmarshal(f64, allocator, "1.7976931348623157e308"));
}
