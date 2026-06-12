// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! JSON Emitter (Stringify)
//!
//! Provides two modes:
//! - stringify: Minified JSON output
//! - debugJson: Sorted keys, non-ASCII escaped for reproducible output
//!
//! Also provides a streaming Encoder for incremental JSON generation.

const std = @import("std");
const json = @import("json.zig");
const unicode = @import("unicode.zig");

const Value = json.Value;
const Member = json.Member;

/// Maximum structural nesting depth when serializing a value tree.
/// A hand-built or otherwise uncapped `Value` deeper than this would overflow
/// the native stack during the recursive walk; instead we return
/// `error.DepthLimit` (SEC-0021). Matches the parser/CBOR `max_depth` (256).
pub const max_serialize_depth: usize = 256;

/// Streaming JSON encoder options
pub const EncoderOptions = struct {
    /// Indentation string (null for minified output)
    indent: ?[]const u8 = null,
    /// Escape forward slashes
    escape_slash: bool = false,
    /// Escape non-ASCII characters as \uXXXX
    escape_non_ascii: bool = false,
};

/// Streaming JSON encoder for incremental generation
/// Provides SAX-style JSON building with beginObject/endObject pattern
pub fn Encoder(comptime WriterType: type) type {
    return struct {
        writer: WriterType,
        options: EncoderOptions,
        /// Stack to track context (object/array) and first element status
        state_stack: std.ArrayList(State),
        allocator: std.mem.Allocator,
        depth: usize,

        const Self = @This();
        // `DepthLimit` (SEC-0026) mirrors the buffered emitValue bound so a
        // maliciously deep Value returns an error instead of overflowing the
        // native stack during the streaming walk.
        const Error = error{ WriteFailed, DepthLimit } || std.mem.Allocator.Error;

        const StateKind = enum { object, array };
        const State = struct {
            kind: StateKind,
            first: bool,
        };

        /// Initialize a new streaming encoder
        pub fn init(allocator: std.mem.Allocator, writer: WriterType, options: EncoderOptions) Self {
            return .{
                .writer = writer,
                .options = options,
                .state_stack = .empty,
                .allocator = allocator,
                .depth = 0,
            };
        }

        /// Clean up encoder resources
        pub fn deinit(self: *Self) void {
            self.state_stack.deinit(self.allocator);
        }

        /// Begin a JSON object
        pub fn beginObject(self: *Self) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.writeByte('{');
            try self.state_stack.append(self.allocator, .{ .kind = .object, .first = true });
            self.depth += 1;
        }

        /// End the current JSON object
        pub fn endObject(self: *Self) Error!void {
            if (self.state_stack.items.len == 0) return error.OutOfMemory; // Invalid state
            const last_idx = self.state_stack.items.len - 1;
            const state = self.state_stack.items[last_idx];
            self.state_stack.items.len = last_idx;
            if (state.kind != .object) return error.OutOfMemory; // Mismatched end
            self.depth -= 1;
            if (!state.first) {
                try self.writeNewline();
            }
            try self.writer.writeByte('}');
            self.markNotFirst();
        }

        /// Begin a JSON array
        pub fn beginArray(self: *Self) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.writeByte('[');
            try self.state_stack.append(self.allocator, .{ .kind = .array, .first = true });
            self.depth += 1;
        }

        /// End the current JSON array
        pub fn endArray(self: *Self) Error!void {
            if (self.state_stack.items.len == 0) return error.OutOfMemory; // Invalid state
            const last_idx = self.state_stack.items.len - 1;
            const state = self.state_stack.items[last_idx];
            self.state_stack.items.len = last_idx;
            if (state.kind != .array) return error.OutOfMemory; // Mismatched end
            self.depth -= 1;
            if (!state.first) {
                try self.writeNewline();
            }
            try self.writer.writeByte(']');
            self.markNotFirst();
        }

        /// Write an object key (must be inside an object)
        pub fn writeKey(self: *Self, key: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try self.writeNewline();
            try self.writeStringValue(key);
            try self.writer.writeByte(':');
            if (self.options.indent != null) try self.writer.writeByte(' ');
            // Don't mark as not-first yet, the value will do that
            if (self.state_stack.items.len > 0) {
                self.state_stack.items[self.state_stack.items.len - 1].first = true;
            }
        }

        /// Write a null value
        pub fn writeNull(self: *Self) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.writeAll("null");
            self.markNotFirst();
        }

        /// Write a boolean value
        pub fn writeBool(self: *Self, value: bool) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.writeAll(if (value) "true" else "false");
            self.markNotFirst();
        }

        /// Write a string value
        pub fn writeString(self: *Self, value: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try self.writeStringValue(value);
            self.markNotFirst();
        }

        /// Write an integer value
        pub fn writeInt(self: *Self, value: anytype) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.print("{d}", .{value});
            self.markNotFirst();
        }

        /// Write a float value
        pub fn writeFloat(self: *Self, value: anytype) Error!void {
            try self.writeCommaIfNeeded();
            const f: f64 = if (@TypeOf(value) == comptime_float) value else @floatCast(value);
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try self.writer.writeAll("null");
            } else {
                try self.writer.print("{d}", .{value});
            }
            self.markNotFirst();
        }

        /// Write a raw JSON value (must be valid JSON)
        pub fn writeRaw(self: *Self, raw: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try self.writer.writeAll(raw);
            self.markNotFirst();
        }

        /// Write a json.Value
        pub fn writeValue(self: *Self, value: Value) Error!void {
            return self.writeValueDepth(value, 0);
        }

        /// Recursive worker for `writeValue` carrying the structural depth.
        /// SEC-0026: a hand-built or CBOR-decoded `Value` deeper than
        /// `max_serialize_depth` would overflow the native stack here; bound it
        /// and return `error.DepthLimit`, matching the buffered `emitValue`
        /// walker (SEC-0021).
        fn writeValueDepth(self: *Self, value: Value, depth: usize) Error!void {
            if (depth > max_serialize_depth) return error.DepthLimit;
            switch (value) {
                .null => try self.writeNull(),
                .bool => |b| try self.writeBool(b),
                .num => |n| try self.writeRaw(n.lexeme),
                .str => |s| try self.writeString(s),
                .arr => |arr| {
                    try self.beginArray();
                    for (arr) |item| {
                        try self.writeValueDepth(item, depth + 1);
                    }
                    try self.endArray();
                },
                .obj => |obj| {
                    try self.beginObject();
                    for (obj) |m| {
                        try self.writeKey(m.k);
                        try self.writeValueDepth(m.v, depth + 1);
                    }
                    try self.endObject();
                },
            }
        }

        // Internal helpers

        fn writeCommaIfNeeded(self: *Self) Error!void {
            if (self.state_stack.items.len > 0) {
                const state = &self.state_stack.items[self.state_stack.items.len - 1];
                if (!state.first) {
                    try self.writer.writeByte(',');
                }
            }
        }

        fn markNotFirst(self: *Self) void {
            if (self.state_stack.items.len > 0) {
                self.state_stack.items[self.state_stack.items.len - 1].first = false;
            }
        }

        fn writeNewline(self: *Self) Error!void {
            if (self.options.indent) |indent| {
                try self.writer.writeByte('\n');
                for (0..self.depth) |_| {
                    try self.writer.writeAll(indent);
                }
            }
        }

        fn writeStringValue(self: *Self, s: []const u8) Error!void {
            try self.writer.writeByte('"');

            var i: usize = 0;
            while (i < s.len) {
                const c = s[i];

                if (c == '"') {
                    try self.writer.writeAll("\\\"");
                    i += 1;
                } else if (c == '\\') {
                    try self.writer.writeAll("\\\\");
                    i += 1;
                } else if (c == '\n') {
                    try self.writer.writeAll("\\n");
                    i += 1;
                } else if (c == '\r') {
                    try self.writer.writeAll("\\r");
                    i += 1;
                } else if (c == '\t') {
                    try self.writer.writeAll("\\t");
                    i += 1;
                } else if (c == 0x08) {
                    try self.writer.writeAll("\\b");
                    i += 1;
                } else if (c == 0x0C) {
                    try self.writer.writeAll("\\f");
                    i += 1;
                } else if (c == '/' and self.options.escape_slash) {
                    try self.writer.writeAll("\\/");
                    i += 1;
                } else if (c < 0x20) {
                    try self.writer.writeAll("\\u00");
                    const hex = "0123456789ABCDEF";
                    try self.writer.writeByte(hex[(c >> 4) & 0xF]);
                    try self.writer.writeByte(hex[c & 0xF]);
                    i += 1;
                } else if (c >= 0x80) {
                    // Multi-byte UTF-8: decode with a validating decoder so
                    // U+2028/U+2029 are detected and malformed input never yields
                    // a malformed escape (SEC-0020).
                    const decoded = decodeScalar(s[i..]);
                    const cp = decoded.cp;
                    const consumed = decoded.len;

                    if (cp == 0x2028 or cp == 0x2029) {
                        // Always escape JS line/paragraph separators (SEC-0020).
                        try self.writeUnicodeEscape(@intCast(cp));
                        i += consumed;
                    } else if (!decoded.valid) {
                        try self.writeUnicodeEscape(0xFFFD);
                        i += consumed;
                    } else if (self.options.escape_non_ascii) {
                        if (cp <= 0xFFFF) {
                            try self.writeUnicodeEscape(@intCast(cp));
                        } else {
                            const hi: u16 = @intCast(((cp - 0x10000) >> 10) + 0xD800);
                            const lo: u16 = @intCast(((cp - 0x10000) & 0x3FF) + 0xDC00);
                            try self.writeUnicodeEscape(hi);
                            try self.writeUnicodeEscape(lo);
                        }
                        i += consumed;
                    } else {
                        try self.writer.writeAll(s[i..][0..consumed]);
                        i += consumed;
                    }
                } else {
                    try self.writer.writeByte(c);
                    i += 1;
                }
            }

            try self.writer.writeByte('"');
        }

        fn writeUnicodeEscape(self: *Self, cp: u16) Error!void {
            const hex = "0123456789ABCDEF";
            try self.writer.writeAll("\\u");
            try self.writer.writeByte(hex[(cp >> 12) & 0xF]);
            try self.writer.writeByte(hex[(cp >> 8) & 0xF]);
            try self.writer.writeByte(hex[(cp >> 4) & 0xF]);
            try self.writer.writeByte(hex[cp & 0xF]);
        }
    };
}

/// Create a streaming encoder for any writer type
pub fn encoder(allocator: std.mem.Allocator, writer: anytype, options: EncoderOptions) Encoder(@TypeOf(writer)) {
    return Encoder(@TypeOf(writer)).init(allocator, writer, options);
}

/// Stringify a value to minified JSON
pub fn stringify(a: std.mem.Allocator, v: Value) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    // Pre-reserve output capacity from a structural size estimate to avoid the
    // log2(N) doubling reallocations from an empty buffer (PERF-0005).
    try buf.ensureTotalCapacity(a, estimateSize(v, 0));
    try emitValue(a, &buf, v, false, 0);
    return buf.toOwnedSlice(a);
}

/// Debug JSON: sorted keys, non-ASCII escaped
pub fn debugJson(a: std.mem.Allocator, v: Value) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.ensureTotalCapacity(a, estimateSize(v, 0));
    try emitValue(a, &buf, v, true, 0);
    return buf.toOwnedSlice(a);
}

/// Estimate the serialized byte size of a value tree to pre-reserve output
/// capacity (PERF-0005). Bounded so a maliciously deep tree does not itself
/// overflow the stack here; emitValue enforces the hard depth limit.
fn estimateSize(v: Value, depth: usize) usize {
    if (depth > max_serialize_depth) return 0;
    return switch (v) {
        .null => 4,
        .bool => 5,
        .num => |n| n.lexeme.len,
        .str => |s| s.len + 2,
        .arr => |arr| blk: {
            var total: usize = 2; // brackets
            for (arr) |item| total += estimateSize(item, depth + 1) + 1; // + comma
            break :blk total;
        },
        .obj => |obj| blk: {
            var total: usize = 2; // braces
            for (obj) |m| total += m.k.len + 3 + estimateSize(m.v, depth + 1) + 1; // key+quotes+colon+comma
            break :blk total;
        },
    };
}

fn emitValue(a: std.mem.Allocator, buf: *std.ArrayList(u8), v: Value, debug_mode: bool, depth: usize) !void {
    // Bound structural recursion so a maliciously deep value cannot overflow the
    // native stack (SEC-0021).
    if (depth > max_serialize_depth) return error.DepthLimit;

    switch (v) {
        .null => try buf.appendSlice(a, "null"),
        .bool => |b| try buf.appendSlice(a, if (b) "true" else "false"),
        .num => |n| try buf.appendSlice(a, n.lexeme),
        .str => |s| try emitString(a, buf, s, debug_mode),
        .arr => |arr| {
            try buf.append(a, '[');
            for (arr, 0..) |item, i| {
                if (i > 0) try buf.append(a, ',');
                try emitValue(a, buf, item, debug_mode, depth + 1);
            }
            try buf.append(a, ']');
        },
        .obj => |obj| {
            try buf.append(a, '{');

            if (debug_mode) {
                // Sort keys for reproducible output
                const sorted = try a.alloc(Member, obj.len);
                defer a.free(sorted);
                @memcpy(sorted, obj);

                std.mem.sort(Member, sorted, {}, struct {
                    fn lessThan(_: void, lhs: Member, rhs: Member) bool {
                        return std.mem.order(u8, lhs.k, rhs.k) == .lt;
                    }
                }.lessThan);

                for (sorted, 0..) |m, i| {
                    if (i > 0) try buf.append(a, ',');
                    try emitString(a, buf, m.k, debug_mode);
                    try buf.append(a, ':');
                    try emitValue(a, buf, m.v, debug_mode, depth + 1);
                }
            } else {
                for (obj, 0..) |m, i| {
                    if (i > 0) try buf.append(a, ',');
                    try emitString(a, buf, m.k, debug_mode);
                    try buf.append(a, ':');
                    try emitValue(a, buf, m.v, debug_mode, depth + 1);
                }
            }

            try buf.append(a, '}');
        },
    }
}

fn emitString(a: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8, escape_non_ascii: bool) !void {
    try buf.append(a, '"');

    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];

        if (c == '"') {
            try buf.appendSlice(a, "\\\"");
            i += 1;
        } else if (c == '\\') {
            try buf.appendSlice(a, "\\\\");
            i += 1;
        } else if (c == '\n') {
            try buf.appendSlice(a, "\\n");
            i += 1;
        } else if (c == '\r') {
            try buf.appendSlice(a, "\\r");
            i += 1;
        } else if (c == '\t') {
            try buf.appendSlice(a, "\\t");
            i += 1;
        } else if (c == 0x08) {
            try buf.appendSlice(a, "\\b");
            i += 1;
        } else if (c == 0x0C) {
            try buf.appendSlice(a, "\\f");
            i += 1;
        } else if (c < 0x20) {
            // Control characters
            try buf.appendSlice(a, "\\u00");
            const hex = "0123456789ABCDEF";
            try buf.append(a, hex[(c >> 4) & 0xF]);
            try buf.append(a, hex[c & 0xF]);
            i += 1;
        } else if (c >= 0x80) {
            // Multi-byte UTF-8. Decode the sequence with a validating decoder so
            // U+2028/U+2029 can be detected and surrogate/out-of-range code
            // points never produce malformed escapes (SEC-0020).
            const decoded = decodeScalar(s[i..]);
            const cp = decoded.cp;
            const consumed = decoded.len;

            // U+2028 (LINE SEPARATOR) and U+2029 (PARAGRAPH SEPARATOR) are valid
            // JSON whitespace but break out of a JS string literal when the JSON
            // is embedded in <script>/JSONP. Always escape them (SEC-0020).
            if (cp == 0x2028 or cp == 0x2029) {
                try emitUnicodeEscape(a, buf, @intCast(cp));
                i += consumed;
            } else if (!decoded.valid) {
                // Invalid UTF-8 -> emit a replacement-character escape rather than
                // raw bytes or a malformed surrogate escape (SEC-0020).
                try emitUnicodeEscape(a, buf, 0xFFFD);
                i += consumed;
            } else if (escape_non_ascii) {
                if (cp <= 0xFFFF) {
                    try emitUnicodeEscape(a, buf, @intCast(cp));
                } else {
                    // Surrogate pair for characters > U+FFFF
                    const hi: u16 = @intCast(((cp - 0x10000) >> 10) + 0xD800);
                    const lo: u16 = @intCast(((cp - 0x10000) & 0x3FF) + 0xDC00);
                    try emitUnicodeEscape(a, buf, hi);
                    try emitUnicodeEscape(a, buf, lo);
                }
                i += consumed;
            } else {
                // Valid, non-separator code point with escaping off: pass the raw
                // UTF-8 bytes through unchanged.
                try buf.appendSlice(a, s[i..][0..consumed]);
                i += consumed;
            }
        } else {
            // Run of ordinary ASCII characters that need no escaping; append the
            // whole run at once instead of byte-by-byte (PERF-0005).
            const start = i;
            while (i < s.len) : (i += 1) {
                const d = s[i];
                if (d < 0x20 or d >= 0x80 or d == '"' or d == '\\') break;
            }
            try buf.appendSlice(a, s[start..i]);
        }
    }

    try buf.append(a, '"');
}

/// Result of decoding one scalar from a UTF-8 byte slice on the escape path.
const ScalarDecode = struct { cp: u21, len: usize, valid: bool };

/// Decode the leading UTF-8 scalar from `s` using the validating decoder.
/// On any malformed lead/length/sequence, reports `valid = false` and advances
/// past exactly one byte so the caller makes forward progress without UB.
fn decodeScalar(s: []const u8) ScalarDecode {
    const seq_len = unicode.utf8SeqLen(s[0]) catch return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    if (seq_len > s.len) return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    const seq = s[0..seq_len];
    if (!unicode.isValidUtf8Seq(seq)) return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    const cp = unicode.decodeUtf8(seq) catch return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    return .{ .cp = cp, .len = seq_len, .valid = true };
}

fn emitUnicodeEscape(a: std.mem.Allocator, buf: *std.ArrayList(u8), cp: u16) !void {
    const hex = "0123456789ABCDEF";
    try buf.appendSlice(a, "\\u");
    try buf.append(a, hex[(cp >> 12) & 0xF]);
    try buf.append(a, hex[(cp >> 8) & 0xF]);
    try buf.append(a, hex[(cp >> 4) & 0xF]);
    try buf.append(a, hex[cp & 0xF]);
}

test "stringify null" {
    const result = try stringify(std.testing.allocator, .null);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("null", result);
}

test "stringify bool" {
    const result = try stringify(std.testing.allocator, .{ .bool = true });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("true", result);
}

test "stringify string" {
    const result = try stringify(std.testing.allocator, .{ .str = "hello" });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"hello\"", result);
}

test "stringify string with escapes" {
    const result = try stringify(std.testing.allocator, .{ .str = "a\nb" });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"a\\nb\"", result);
}

test "stringify array" {
    var items = [_]Value{ .{ .bool = true }, .{ .bool = false } };
    const result = try stringify(std.testing.allocator, .{ .arr = &items });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("[true,false]", result);
}

test "stringify empty object" {
    var members = [_]Member{};
    const result = try stringify(std.testing.allocator, .{ .obj = &members });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("{}", result);
}

test "debugJson sorts keys" {
    var members = [_]Member{
        .{ .k = "z", .v = .{ .bool = true } },
        .{ .k = "a", .v = .{ .bool = false } },
    };
    const result = try debugJson(std.testing.allocator, .{ .obj = &members });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("{\"a\":false,\"z\":true}", result);
}

test "debugJson escapes non-ascii" {
    const result = try debugJson(std.testing.allocator, .{ .str = "\xC2\xA9" }); // copyright symbol
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"\\u00A9\"", result);
}

test "debugJson escapes emoji as surrogate pair" {
    const result = try debugJson(std.testing.allocator, .{ .str = "\xF0\x9F\x98\x80" }); // grinning face
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"\\uD83D\\uDE00\"", result);
}

test "streaming encoder simple object" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    try enc.beginObject();
    try enc.writeKey("name");
    try enc.writeString("Alice");
    try enc.writeKey("age");
    try enc.writeInt(@as(u32, 30));
    try enc.endObject();

    try std.testing.expectEqualStrings("{\"name\":\"Alice\",\"age\":30}", aw.written());
}

test "streaming encoder nested structure" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    try enc.beginObject();
    try enc.writeKey("user");
    try enc.beginObject();
    try enc.writeKey("id");
    try enc.writeInt(@as(u32, 1));
    try enc.endObject();
    try enc.writeKey("items");
    try enc.beginArray();
    try enc.writeString("a");
    try enc.writeString("b");
    try enc.endArray();
    try enc.endObject();

    try std.testing.expectEqualStrings("{\"user\":{\"id\":1},\"items\":[\"a\",\"b\"]}", aw.written());
}

test "streaming encoder with indent" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var enc = encoder(std.testing.allocator, &aw.writer, .{ .indent = "  " });
    defer enc.deinit();

    try enc.beginObject();
    try enc.writeKey("name");
    try enc.writeString("test");
    try enc.endObject();

    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "  ") != null);
}

test "streaming encoder array values" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    try enc.beginArray();
    try enc.writeNull();
    try enc.writeBool(true);
    try enc.writeInt(@as(i32, 42));
    try enc.writeFloat(@as(f64, 3.14));
    try enc.endArray();

    try std.testing.expectEqualStrings("[null,true,42,3.14]", aw.written());
}

test "streaming encoder writeValue" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    var members = [_]Member{
        .{ .k = "key", .v = .{ .str = "value" } },
    };

    try enc.writeValue(.{ .obj = &members });

    try std.testing.expectEqualStrings("{\"key\":\"value\"}", aw.written());
}

// ============================================================================
// Regression tests for cycle-1 findings (SEC-0020, SEC-0021, PERF-0005)
// ============================================================================

test "stringify escapes U+2028 and U+2029 (SEC-0020)" {
    // U+2028 (E2 80 A8) and U+2029 (E2 80 A9) are valid JSON but break out of a
    // JS string literal when embedded in <script>. They must be escaped even
    // without escape_non_ascii.
    const result = try stringify(std.testing.allocator, .{ .str = "a\u{2028}b\u{2029}c" });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"a\\u2028b\\u2029c\"", result);
}

test "streaming encoder escapes U+2028 and U+2029 (SEC-0020)" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();
    try enc.writeString("x\u{2028}y\u{2029}z");
    try std.testing.expectEqualStrings("\"x\\u2028y\\u2029z\"", aw.written());
}

test "stringify keeps ordinary non-ascii raw by default (SEC-0020)" {
    // Escaping U+2028/9 must not regress normal UTF-8 passthrough.
    const result = try stringify(std.testing.allocator, .{ .str = "caf\u{00E9}" });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"caf\xC3\xA9\"", result);
}

test "emitString invalid utf8 on escape path is handled, not raw (SEC-0020)" {
    // Hand-built Value with a truncated 3-byte lead under escape_non_ascii must
    // go through the validating decoder; it must not emit a raw lone lead byte
    // nor invoke UB. Replacement char is acceptable.
    const result = try debugJson(std.testing.allocator, .{ .str = "\xE2\x80" });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("\"\\uFFFD\\uFFFD\"", result);
}

test "stringify depth-bounds a maliciously deep value (SEC-0021)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var node: Value = .null;
    const depth = max_serialize_depth + 5;
    for (0..depth) |_| {
        const arr = try a.alloc(Value, 1);
        arr[0] = node;
        node = .{ .arr = arr };
    }

    try std.testing.expectError(error.DepthLimit, stringify(std.testing.allocator, node));
    try std.testing.expectError(error.DepthLimit, debugJson(std.testing.allocator, node));
}

test "stringify within depth bound still succeeds (SEC-0021)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var node: Value = .{ .bool = true };
    const depth: usize = 10;
    for (0..depth) |_| {
        const arr = try a.alloc(Value, 1);
        arr[0] = node;
        node = .{ .arr = arr };
    }
    const result = try stringify(std.testing.allocator, node);
    defer std.testing.allocator.free(result);
    try std.testing.expect(result.len == (depth * 2) + 4); // "[" * depth + "true" + "]" * depth
}

test "streaming encoder depth-bounds a maliciously deep value (SEC-0026)" {
    // The streaming writeValue walker must enforce the same depth bound as the
    // buffered emitValue path (SEC-0021); without it a hand-built deep Value
    // overflows the native stack instead of returning error.DepthLimit.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var node: Value = .null;
    const depth = max_serialize_depth + 5;
    for (0..depth) |_| {
        const arr = try a.alloc(Value, 1);
        arr[0] = node;
        node = .{ .arr = arr };
    }

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    try std.testing.expectError(error.DepthLimit, enc.writeValue(node));
}

test "streaming encoder within depth bound still succeeds (SEC-0026)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var node: Value = .{ .bool = true };
    const depth: usize = 10;
    for (0..depth) |_| {
        const arr = try a.alloc(Value, 1);
        arr[0] = node;
        node = .{ .arr = arr };
    }

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var enc = encoder(std.testing.allocator, &aw.writer, .{});
    defer enc.deinit();

    try enc.writeValue(node);
    try std.testing.expectEqual((depth * 2) + 4, aw.written().len); // "[" * depth + "true" + "]" * depth
}

test "stringify of long ascii string is correct (PERF-0005)" {
    // Run-batched appends must not corrupt output.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try arena.allocator().alloc(u8, 5000);
    @memset(s, 'x');
    const result = try stringify(std.testing.allocator, .{ .str = s });
    defer std.testing.allocator.free(result);
    try std.testing.expectEqual(s.len + 2, result.len);
    try std.testing.expectEqual(@as(u8, '"'), result[0]);
    try std.testing.expectEqual(@as(u8, '"'), result[result.len - 1]);
    for (result[1 .. result.len - 1]) |c| try std.testing.expectEqual(@as(u8, 'x'), c);
}
