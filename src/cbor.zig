// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! CBOR Encoding (RFC 8949)
//!
//! Concise Binary Object Representation - a binary data format
//! designed to be a compact superset of JSON semantics.
//!
//! Specification: https://www.rfc-editor.org/rfc/rfc8949
//!
//! Features:
//! - Encode JSON values to CBOR binary format
//! - Decode CBOR binary format to JSON values
//! - Support for all major CBOR types
//! - Compact encoding for small values
//! - Streaming encode/decode support

const std = @import("std");
const json = @import("json.zig");
const encode_mod = @import("encode.zig");
const value_mod = @import("value.zig");

/// CBOR major types (3 high bits of the initial byte)
pub const MajorType = enum(u3) {
    /// Unsigned integer (0-23 in initial byte, or 24-27 for 1-8 byte integers)
    unsigned_int = 0,
    /// Negative integer (-1 - value)
    negative_int = 1,
    /// Byte string
    byte_string = 2,
    /// Text string (UTF-8)
    text_string = 3,
    /// Array
    array = 4,
    /// Map (object)
    map = 5,
    /// Tagged value
    tagged = 6,
    /// Simple/float
    simple_or_float = 7,
};

/// CBOR simple values
pub const SimpleValue = enum(u8) {
    false_val = 20,
    true_val = 21,
    null_val = 22,
    undefined = 23,
    // 24-31 reserved for 1-byte extended values
    half_float = 25,
    single_float = 26,
    double_float = 27,
    break_code = 31,
};

/// Well-known CBOR tags
pub const Tag = enum(u64) {
    /// Standard date/time string (RFC 3339)
    datetime_string = 0,
    /// Epoch-based date/time (seconds since 1970-01-01T00:00Z)
    epoch_datetime = 1,
    /// Positive bignum
    positive_bignum = 2,
    /// Negative bignum
    negative_bignum = 3,
    /// Decimal fraction
    decimal_fraction = 4,
    /// Bigfloat
    bigfloat = 5,
    /// Base64url encoding hint
    base64url = 21,
    /// Base64 encoding hint
    base64 = 22,
    /// Base16 encoding hint
    base16 = 23,
    /// Encoded CBOR data item
    cbor_data = 24,
    /// URI (RFC 3986)
    uri = 32,
    /// Base64url without padding
    base64url_nopad = 33,
    /// Base64
    base64_enc = 34,
    /// Regular expression
    regex = 35,
    /// MIME message
    mime = 36,
    /// Self-describe CBOR (magic number)
    self_describe = 55799,

    pub fn fromInt(value: u64) ?Tag {
        return std.meta.intToEnum(Tag, value) catch null;
    }
};

/// CBOR encoding options
pub const EncodeOptions = struct {
    /// Use canonical CBOR encoding (deterministic)
    canonical: bool = false,
    /// Maximum nesting depth
    max_depth: u16 = 256,
    /// Encode numbers as minimal size
    minimal_encoding: bool = true,
    /// Add self-describe tag (55799)
    self_describe: bool = false,
};

/// CBOR decoding options
pub const DecodeOptions = struct {
    /// Maximum nesting depth
    max_depth: u16 = 256,
    /// Maximum string length
    max_string_len: usize = 1024 * 1024,
    /// Maximum number of data items, counting map keys, tags and the chunks of
    /// strings. The default is that of `ParseOptions`.
    max_nodes: u32 = 1_000_000,
    /// Allow indefinite length items
    allow_indefinite: bool = true,
    /// Strict mode (reject unknown tags)
    strict: bool = false,
    /// Decode NaN and the infinities as null. By default they fail with
    /// `InvalidFloat`, since JSON cannot represent them.
    non_finite_as_null: bool = false,
    /// Maximum bytes of one data item; `StreamingDecoder` only, which buffers
    /// an item until it is complete. The default is that of
    /// `ParseOptions.max_bytes`.
    max_item_len: usize = 8 * 1024 * 1024,
};

/// CBOR encode/decode errors
pub const CborError = error{
    InvalidMajorType,
    InvalidSimpleValue,
    InvalidUtf8,
    UnexpectedBreak,
    NestingTooDeep,
    StringTooLong,
    /// More data items than `DecodeOptions.max_nodes`.
    NodeLimit,
    /// A streamed item is longer than `DecodeOptions.max_item_len`.
    ItemTooLong,
    UnexpectedEof,
    IntegerOverflow,
    UnsupportedTag,
    InvalidFloat,
    /// Wire-declared length exceeds what the remaining input can possibly
    /// supply (e.g. a definite-length array/map header claiming far more
    /// items than there are bytes left). Guards against unbounded
    /// pre-allocation from an attacker-controlled length prefix.
    InvalidLength,
    /// A chunk of an indefinite-length byte/text string was not a
    /// definite-length string of the matching major type. Per RFC 8949
    /// 3.2.3 the chunks MUST be definite-length strings of the same major
    /// type; in particular a nested indefinite-length string is malformed
    /// (NEW-001 -- also defends against unbounded recursion on such input).
    InvalidString,
    OutOfMemory,
};

/// CBOR Encoder
pub const Encoder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),
    options: EncodeOptions,
    depth: u16,

    pub fn init(allocator: std.mem.Allocator, options: EncodeOptions) Self {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .options = options,
            .depth = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
    }

    /// Get the encoded CBOR bytes
    pub fn toBytes(self: *Self) []const u8 {
        return self.buffer.items;
    }

    /// Get owned copy of encoded bytes
    pub fn toOwnedBytes(self: *Self) ![]u8 {
        return self.buffer.toOwnedSlice(self.allocator);
    }

    /// Reset the encoder for reuse
    pub fn reset(self: *Self) void {
        self.buffer.clearRetainingCapacity();
        self.depth = 0;
    }

    /// Encode a JSON value to CBOR
    pub fn encode(self: *Self, value: json.Value) !void {
        if (self.options.self_describe and self.depth == 0) {
            try self.writeTag(@intFromEnum(Tag.self_describe));
        }

        try self.encodeValue(value);
    }

    fn encodeValue(self: *Self, value: json.Value) CborError!void {
        if (self.depth > self.options.max_depth) {
            return error.NestingTooDeep;
        }

        switch (value) {
            .null => try self.writeSimple(SimpleValue.null_val),
            .bool => |b| try self.writeSimple(if (b) SimpleValue.true_val else SimpleValue.false_val),
            .str => |s| try self.writeTextString(s),
            .num => |n| try self.encodeNumber(n),
            .arr => |arr| {
                self.depth += 1;
                defer self.depth -= 1;

                try self.writeArrayHeader(arr.len);
                for (arr) |item| {
                    try self.encodeValue(item);
                }
            },
            .obj => |obj| {
                self.depth += 1;
                defer self.depth -= 1;

                if (self.options.canonical) {
                    try self.encodeMapCanonical(obj);
                } else {
                    try self.writeMapHeader(obj.len);
                    for (obj) |member| {
                        try self.writeTextString(member.k);
                        try self.encodeValue(member.v);
                    }
                }
            },
        }
    }

    fn encodeNumber(self: *Self, num: json.Number) !void {
        // Try to parse as integer first
        const lexeme = num.lexeme;

        // Check for special values
        if (std.mem.eql(u8, lexeme, "NaN")) {
            try self.writeFloat64(std.math.nan(f64));
            return;
        }
        if (std.mem.eql(u8, lexeme, "Infinity")) {
            try self.writeFloat64(std.math.inf(f64));
            return;
        }
        if (std.mem.eql(u8, lexeme, "-Infinity")) {
            try self.writeFloat64(-std.math.inf(f64));
            return;
        }

        // Try integer parsing
        if (std.mem.indexOf(u8, lexeme, ".") == null and
            std.mem.indexOf(u8, lexeme, "e") == null and
            std.mem.indexOf(u8, lexeme, "E") == null)
        {
            if (num.sign >= 0) {
                // Unsigned integer
                const val = std.fmt.parseInt(u64, lexeme, 10) catch {
                    // Fall through to float
                    const f = std.fmt.parseFloat(f64, lexeme) catch return error.InvalidFloat;
                    try self.writeFloat64(f);
                    return;
                };
                try self.writeUnsignedInt(val);
            } else {
                // Negative integer: CBOR stores -1 - value in 64 bits.
                const val = std.fmt.parseInt(i65, lexeme, 10) catch {
                    const f = std.fmt.parseFloat(f64, lexeme) catch return error.InvalidFloat;
                    try self.writeFloat64(f);
                    return;
                };
                if (val < 0) {
                    try self.writeNegativeInt(@intCast(-(val + 1)));
                } else {
                    try self.writeUnsignedInt(@intCast(val));
                }
            }
        } else {
            // Float
            const f = std.fmt.parseFloat(f64, lexeme) catch return error.InvalidFloat;
            try self.writeFloat64(f);
        }
    }

    fn encodeMapCanonical(self: *Self, obj: []const json.Member) !void {
        // For canonical encoding, sort keys by:
        // 1. Length (shorter first)
        // 2. Lexicographic order

        // Create sorted indices
        const indices = try self.allocator.alloc(usize, obj.len);
        defer self.allocator.free(indices);
        for (indices, 0..) |*idx, i| {
            idx.* = i;
        }

        // Sort by canonical key order
        std.mem.sort(usize, indices, obj, struct {
            pub fn lessThan(context: []const json.Member, a: usize, b: usize) bool {
                const key_a = context[a].k;
                const key_b = context[b].k;

                // Shorter keys first
                if (key_a.len != key_b.len) {
                    return key_a.len < key_b.len;
                }

                // Lexicographic order
                return std.mem.lessThan(u8, key_a, key_b);
            }
        }.lessThan);

        try self.writeMapHeader(obj.len);
        for (indices) |idx| {
            try self.writeTextString(obj[idx].k);
            try self.encodeValue(obj[idx].v);
        }
    }

    // =========================================================================
    // Low-level encoding functions
    // =========================================================================

    fn writeInitialByte(self: *Self, major: MajorType, additional: u5) !void {
        const byte = (@as(u8, @intFromEnum(major)) << 5) | @as(u8, additional);
        try self.buffer.append(self.allocator, byte);
    }

    fn writeUnsignedInt(self: *Self, value: u64) !void {
        try self.writeTypedInt(.unsigned_int, value);
    }

    fn writeNegativeInt(self: *Self, value: u64) !void {
        try self.writeTypedInt(.negative_int, value);
    }

    fn writeTypedInt(self: *Self, major: MajorType, value: u64) !void {
        if (value <= 23) {
            try self.writeInitialByte(major, @intCast(value));
        } else if (value <= 0xFF) {
            try self.writeInitialByte(major, 24);
            try self.buffer.append(self.allocator, @intCast(value));
        } else if (value <= 0xFFFF) {
            try self.writeInitialByte(major, 25);
            try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(value))));
        } else if (value <= 0xFFFFFFFF) {
            try self.writeInitialByte(major, 26);
            try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(value))));
        } else {
            try self.writeInitialByte(major, 27);
            try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u64, value)));
        }
    }

    fn writeByteString(self: *Self, data: []const u8) !void {
        try self.writeTypedInt(.byte_string, data.len);
        try self.buffer.appendSlice(self.allocator, data);
    }

    fn writeTextString(self: *Self, text: []const u8) !void {
        try self.writeTypedInt(.text_string, text.len);
        try self.buffer.appendSlice(self.allocator, text);
    }

    fn writeArrayHeader(self: *Self, length: usize) !void {
        try self.writeTypedInt(.array, length);
    }

    fn writeMapHeader(self: *Self, length: usize) !void {
        try self.writeTypedInt(.map, length);
    }

    fn writeTag(self: *Self, tag: u64) !void {
        try self.writeTypedInt(.tagged, tag);
    }

    fn writeSimple(self: *Self, value: SimpleValue) !void {
        const v = @intFromEnum(value);
        if (v <= 23) {
            try self.writeInitialByte(.simple_or_float, @intCast(v));
        } else {
            try self.writeInitialByte(.simple_or_float, 24);
            try self.buffer.append(self.allocator, v);
        }
    }

    fn writeFloat16(self: *Self, value: f16) !void {
        try self.writeInitialByte(.simple_or_float, 25);
        try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, @bitCast(value))));
    }

    fn writeFloat32(self: *Self, value: f32) !void {
        try self.writeInitialByte(.simple_or_float, 26);
        try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, @bitCast(value))));
    }

    fn writeFloat64(self: *Self, value: f64) !void {
        if (self.options.minimal_encoding) {
            // Try smaller representations
            const f32_val: f32 = @floatCast(value);
            if (@as(f64, f32_val) == value) {
                // Check f16
                const f16_val: f16 = @floatCast(f32_val);
                if (@as(f32, f16_val) == f32_val) {
                    return self.writeFloat16(f16_val);
                }
                return self.writeFloat32(f32_val);
            }
        }

        try self.writeInitialByte(.simple_or_float, 27);
        try self.buffer.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToBig(u64, @bitCast(value))));
    }

    /// Write an indefinite length array start
    pub fn writeIndefiniteArrayStart(self: *Self) !void {
        try self.writeInitialByte(.array, 31);
    }

    /// Write an indefinite length map start
    pub fn writeIndefiniteMapStart(self: *Self) !void {
        try self.writeInitialByte(.map, 31);
    }

    /// Write a break code (end of indefinite length item)
    pub fn writeBreak(self: *Self) !void {
        try self.writeSimple(.break_code);
    }
};

/// CBOR Decoder
pub const Decoder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    data: []const u8,
    pos: usize,
    options: DecodeOptions,
    depth: u16,
    nodes: u32,

    pub fn init(allocator: std.mem.Allocator, data: []const u8, options: DecodeOptions) Self {
        return .{
            .allocator = allocator,
            .data = data,
            .pos = 0,
            .options = options,
            .depth = 0,
            .nodes = 0,
        };
    }

    /// Decode CBOR to a JSON value
    pub fn decode(self: *Self) CborError!json.Value {
        return self.decodeValue();
    }

    fn decodeValue(self: *Self) CborError!json.Value {
        // NEW-001: enforce the recursion cap here, in the single entry point for
        // every value, and account depth on EVERY recursion -- not just for
        // arrays/maps. Tagged values and the chunks of indefinite-length
        // strings also re-enter decodeValue; counting only containers let those
        // paths recurse until the native stack overflowed. The matching
        // increments were removed from decodeArray/decodeMap so depth is counted
        // exactly once per level and the observable container limit is unchanged.
        if (self.depth > self.options.max_depth) {
            return error.NestingTooDeep;
        }
        self.depth += 1;
        defer self.depth -= 1;

        if (self.pos >= self.data.len) {
            return error.UnexpectedEof;
        }
        if (self.nodes >= self.options.max_nodes) return error.NodeLimit;
        self.nodes += 1;

        const initial = self.data[self.pos];
        self.pos += 1;

        const major: MajorType = @enumFromInt(initial >> 5);
        const additional: u5 = @truncate(initial);

        return switch (major) {
            .unsigned_int => self.decodeUnsignedInt(additional),
            .negative_int => self.decodeNegativeInt(additional),
            .byte_string => self.decodeByteString(additional),
            .text_string => self.decodeTextString(additional),
            .array => self.decodeArray(additional),
            .map => self.decodeMap(additional),
            .tagged => self.decodeTagged(additional),
            .simple_or_float => self.decodeSimpleOrFloat(additional),
        };
    }

    fn readBytes(self: *Self, count: usize) ![]const u8 {
        // Non-wrapping bounds check: `self.pos + count` can overflow when
        // `count` is attacker-controlled and large (see ASR-018). Confirm
        // `pos <= len` first, then compare against the remaining budget.
        if (self.pos > self.data.len or count > self.data.len - self.pos) {
            return error.UnexpectedEof;
        }
        const result = self.data[self.pos..][0..count];
        self.pos += count;
        return result;
    }

    /// Number of unconsumed bytes remaining in the input.
    fn remaining(self: *Self) usize {
        return if (self.pos <= self.data.len) self.data.len - self.pos else 0;
    }

    fn readArgument(self: *Self, additional: u5) !u64 {
        if (additional <= 23) {
            return additional;
        }
        switch (additional) {
            24 => {
                const bytes = try self.readBytes(1);
                return bytes[0];
            },
            25 => {
                const bytes = try self.readBytes(2);
                return std.mem.bigToNative(u16, @bitCast(bytes[0..2].*));
            },
            26 => {
                const bytes = try self.readBytes(4);
                return std.mem.bigToNative(u32, @bitCast(bytes[0..4].*));
            },
            27 => {
                const bytes = try self.readBytes(8);
                return std.mem.bigToNative(u64, @bitCast(bytes[0..8].*));
            },
            31 => return 0xFFFFFFFFFFFFFFFF, // Indefinite length marker
            else => return error.InvalidSimpleValue,
        }
    }

    fn decodeUnsignedInt(self: *Self, additional: u5) !json.Value {
        const value = try self.readArgument(additional);
        var buf: [32]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        return value_mod.number(self.allocator, formatted);
    }

    fn decodeNegativeInt(self: *Self, additional: u5) !json.Value {
        const value = try self.readArgument(additional);
        // CBOR negative int is -1 - value
        const actual: i128 = -1 - @as(i128, value);

        var buf: [40]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{d}", .{actual}) catch unreachable;
        return value_mod.number(self.allocator, formatted);
    }

    fn decodeByteString(self: *Self, additional: u5) !json.Value {
        const length = try self.readArgument(additional);

        if (length == 0xFFFFFFFFFFFFFFFF) {
            // Indefinite length
            if (!self.options.allow_indefinite) {
                return error.InvalidMajorType;
            }
            return self.decodeIndefiniteByteString();
        }

        if (length > self.options.max_string_len) {
            return error.StringTooLong;
        }

        const bytes = try self.readBytes(@intCast(length));
        // Encode as base64 for JSON representation
        const base64 = try encodeBase64(self.allocator, bytes);
        return .{ .str = base64 };
    }

    fn decodeIndefiniteByteString(self: *Self) !json.Value {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);

        while (true) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            if (self.data[self.pos] == 0xFF) {
                self.pos += 1; // consume break
                break;
            }

            // RFC 8949 3.2.3: every chunk MUST be a definite-length byte string
            // of the same major type. Reject anything else (notably a nested
            // indefinite-length string) up front, before recursing -- this is
            // both spec-correctness and defense-in-depth against the NEW-001
            // unbounded-recursion DoS.
            try self.expectDefiniteStringChunk(.byte_string);

            const chunk = try self.decodeValue();
            if (chunk != .str) {
                freeValue(self.allocator, chunk);
                return error.InvalidString;
            }
            // Decode base64 back to bytes and append
            // For simplicity, we'll just concatenate the base64 strings
            try result.appendSlice(self.allocator, chunk.str);
            self.allocator.free(chunk.str);
        }

        return .{ .str = try result.toOwnedSlice(self.allocator) };
    }

    /// RFC 8949 3.2.3 guard for indefinite-length string chunks. Peeks (without
    /// consuming) the next item's initial byte and requires it to be a
    /// definite-length string of the expected major type. Rejects nested
    /// indefinite-length strings (additional == 31) and any other major type.
    fn expectDefiniteStringChunk(self: *Self, expected: MajorType) CborError!void {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const initial = self.data[self.pos];
        const major: MajorType = @enumFromInt(initial >> 5);
        const additional: u5 = @truncate(initial);
        if (major != expected or additional == 31) {
            return error.InvalidString;
        }
    }

    fn decodeTextString(self: *Self, additional: u5) !json.Value {
        const length = try self.readArgument(additional);

        if (length == 0xFFFFFFFFFFFFFFFF) {
            // Indefinite length
            if (!self.options.allow_indefinite) {
                return error.InvalidMajorType;
            }
            return self.decodeIndefiniteTextString();
        }

        if (length > self.options.max_string_len) {
            return error.StringTooLong;
        }

        const bytes = try self.readBytes(@intCast(length));
        // Validate UTF-8
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            return error.InvalidUtf8;
        }
        return .{ .str = try self.allocator.dupe(u8, bytes) };
    }

    fn decodeIndefiniteTextString(self: *Self) !json.Value {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);

        while (true) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            if (self.data[self.pos] == 0xFF) {
                self.pos += 1; // consume break
                break;
            }

            // RFC 8949 3.2.3: every chunk MUST be a definite-length text string.
            // See decodeIndefiniteByteString for the rationale (NEW-001).
            try self.expectDefiniteStringChunk(.text_string);

            const chunk = try self.decodeValue();
            if (chunk != .str) {
                freeValue(self.allocator, chunk);
                return error.InvalidString;
            }
            try result.appendSlice(self.allocator, chunk.str);
            self.allocator.free(chunk.str);
        }

        return .{ .str = try result.toOwnedSlice(self.allocator) };
    }

    fn decodeArray(self: *Self, additional: u5) !json.Value {
        // NEW-001: depth is now accounted in decodeValue (the single recursion
        // entry point), so this no longer increments self.depth -- doing so here
        // would double-count and halve the effective limit.
        const length = try self.readArgument(additional);

        if (length == 0xFFFFFFFFFFFFFFFF) {
            // Indefinite length
            if (!self.options.allow_indefinite) {
                return error.InvalidMajorType;
            }
            return self.decodeIndefiniteArray();
        }

        // ASR-004: every element occupies at least one byte, so a longer array
        // cannot be complete. Containers around this one may count the same
        // bytes, so memory is only taken for elements that are there.
        if (length > self.remaining()) {
            return error.InvalidLength;
        }

        // ASR-012: free already-decoded elements on a late error.
        var items: std.ArrayList(json.Value) = .empty;
        errdefer {
            for (items.items) |item| {
                freeValue(self.allocator, item);
            }
            items.deinit(self.allocator);
        }

        var i: u64 = 0;
        while (i < length) : (i += 1) {
            const item = try self.decodeValue();
            errdefer freeValue(self.allocator, item);
            try items.append(self.allocator, item);
        }

        return .{ .arr = try items.toOwnedSlice(self.allocator) };
    }

    fn decodeIndefiniteArray(self: *Self) !json.Value {
        var items: std.ArrayList(json.Value) = .empty;
        errdefer {
            for (items.items) |item| {
                freeValue(self.allocator, item);
            }
            items.deinit(self.allocator);
        }

        while (true) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            if (self.data[self.pos] == 0xFF) {
                self.pos += 1; // consume break
                break;
            }

            const item = try self.decodeValue();
            errdefer freeValue(self.allocator, item);
            try items.append(self.allocator, item);
        }

        return .{ .arr = try items.toOwnedSlice(self.allocator) };
    }

    fn decodeMap(self: *Self, additional: u5) !json.Value {
        // NEW-001: depth is accounted in decodeValue now; see decodeArray.
        const length = try self.readArgument(additional);

        if (length == 0xFFFFFFFFFFFFFFFF) {
            // Indefinite length
            if (!self.options.allow_indefinite) {
                return error.InvalidMajorType;
            }
            return self.decodeIndefiniteMap();
        }

        // ASR-004: every pair occupies at least two bytes; see decodeArray.
        if (length > self.remaining() / 2) {
            return error.InvalidLength;
        }

        // ASR-012: free already-decoded members (and any dangling key) on a
        // late error.
        var members: std.ArrayList(json.Member) = .empty;
        errdefer {
            for (members.items) |m| {
                self.allocator.free(m.k);
                freeValue(self.allocator, m.v);
            }
            members.deinit(self.allocator);
        }

        var i: u64 = 0;
        while (i < length) : (i += 1) {
            const key = try self.decodeValue();
            if (key != .str) {
                freeValue(self.allocator, key);
                return error.InvalidMajorType;
            }
            // Ensure the key is freed if decoding the value fails.
            errdefer self.allocator.free(key.str);

            const value = try self.decodeValue();
            errdefer freeValue(self.allocator, value);
            try members.append(self.allocator, .{ .k = key.str, .v = value });
        }

        return .{ .obj = try members.toOwnedSlice(self.allocator) };
    }

    fn decodeIndefiniteMap(self: *Self) !json.Value {
        var members: std.ArrayList(json.Member) = .empty;
        errdefer {
            for (members.items) |m| {
                self.allocator.free(m.k);
                freeValue(self.allocator, m.v);
            }
            members.deinit(self.allocator);
        }

        while (true) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            if (self.data[self.pos] == 0xFF) {
                self.pos += 1; // consume break
                break;
            }

            const key = try self.decodeValue();
            if (key != .str) {
                freeValue(self.allocator, key);
                return error.InvalidMajorType;
            }
            errdefer self.allocator.free(key.str);

            const value = try self.decodeValue();
            errdefer freeValue(self.allocator, value);
            try members.append(self.allocator, .{ .k = key.str, .v = value });
        }

        return .{ .obj = try members.toOwnedSlice(self.allocator) };
    }

    fn decodeTagged(self: *Self, additional: u5) !json.Value {
        const tag = try self.readArgument(additional);

        // Skip self-describe tag
        if (tag == @intFromEnum(Tag.self_describe)) {
            return self.decodeValue();
        }

        // For other tags, just decode the value
        // A more complete implementation would handle specific tags
        const value = try self.decodeValue();

        // For now, return the value without tag information
        // JSON doesn't have a standard way to represent CBOR tags
        return value;
    }

    fn decodeSimpleOrFloat(self: *Self, additional: u5) !json.Value {
        switch (additional) {
            20 => return .{ .bool = false },
            21 => return .{ .bool = true },
            22 => return .null,
            23 => return .null, // undefined -> null in JSON
            24 => {
                const simple = try self.readBytes(1);
                if (simple[0] == 22) return .null;
                if (simple[0] == 23) return .null; // undefined
                return error.InvalidSimpleValue;
            },
            25 => {
                // Half-precision float
                const bytes = try self.readBytes(2);
                const bits = std.mem.bigToNative(u16, @bitCast(bytes[0..2].*));
                const f16_val: f16 = @bitCast(bits);
                const f64_val: f64 = f16_val;
                return floatToValue(self.allocator, self.options, f64_val);
            },
            26 => {
                // Single-precision float
                const bytes = try self.readBytes(4);
                const bits = std.mem.bigToNative(u32, @bitCast(bytes[0..4].*));
                const f32_val: f32 = @bitCast(bits);
                return floatToValue(self.allocator, self.options, f32_val);
            },
            27 => {
                // Double-precision float
                const bytes = try self.readBytes(8);
                const bits = std.mem.bigToNative(u64, @bitCast(bytes[0..8].*));
                const f64_val: f64 = @bitCast(bits);
                return floatToValue(self.allocator, self.options, f64_val);
            },
            31 => return error.UnexpectedBreak,
            else => return error.InvalidSimpleValue,
        }
    }
};

// =============================================================================
// Helper Functions
// =============================================================================

/// Convert a decoded CBOR float into a JSON number value.
///
/// JSON has no NaN and no infinity: they are an error, or null if the options
/// say so.
fn floatToValue(allocator: std.mem.Allocator, options: DecodeOptions, value: f64) CborError!json.Value {
    if (!std.math.isFinite(value)) {
        return if (options.non_finite_as_null) .null else error.InvalidFloat;
    }
    var buf: [encode_mod.float_lexeme_buf_len]u8 = undefined;
    return value_mod.number(allocator, encode_mod.renderFloatLexeme(&buf, value));
}

const freeValue = value_mod.free;

fn encodeBase64(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const output_len = ((data.len + 2) / 3) * 4;
    const output = try allocator.alloc(u8, output_len);
    errdefer allocator.free(output);

    var i: usize = 0;
    var j: usize = 0;

    while (i + 3 <= data.len) {
        const n = (@as(u32, data[i]) << 16) | (@as(u32, data[i + 1]) << 8) | data[i + 2];
        output[j] = alphabet[(n >> 18) & 0x3F];
        output[j + 1] = alphabet[(n >> 12) & 0x3F];
        output[j + 2] = alphabet[(n >> 6) & 0x3F];
        output[j + 3] = alphabet[n & 0x3F];
        i += 3;
        j += 4;
    }

    const remaining = data.len - i;
    if (remaining == 1) {
        const n = @as(u32, data[i]) << 16;
        output[j] = alphabet[(n >> 18) & 0x3F];
        output[j + 1] = alphabet[(n >> 12) & 0x3F];
        output[j + 2] = '=';
        output[j + 3] = '=';
    } else if (remaining == 2) {
        const n = (@as(u32, data[i]) << 16) | (@as(u32, data[i + 1]) << 8);
        output[j] = alphabet[(n >> 18) & 0x3F];
        output[j + 1] = alphabet[(n >> 12) & 0x3F];
        output[j + 2] = alphabet[(n >> 6) & 0x3F];
        output[j + 3] = '=';
    }

    return output;
}

// =============================================================================
// Convenience Functions
// =============================================================================

/// Encode a JSON value to CBOR bytes
pub fn encode(allocator: std.mem.Allocator, value: json.Value, options: EncodeOptions) ![]u8 {
    var encoder = Encoder.init(allocator, options);
    defer encoder.deinit();
    try encoder.encode(value);
    return encoder.toOwnedBytes();
}

/// Decode CBOR bytes to a JSON value
pub fn decode(allocator: std.mem.Allocator, data: []const u8, options: DecodeOptions) !json.Value {
    var decoder = Decoder.init(allocator, data, options);
    return decoder.decode();
}

/// Free a decoded JSON value
pub fn free(allocator: std.mem.Allocator, value: json.Value) void {
    freeValue(allocator, value);
}

// =============================================================================
// Diagnostic Notation
// =============================================================================

/// Convert CBOR to diagnostic notation string
pub fn toDiagnostic(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var decoder = Decoder.init(allocator, data, .{});
    const value = try decoder.decode();
    defer freeValue(allocator, value);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    try valueToDiagnostic(&result, allocator, value);

    return result.toOwnedSlice(allocator);
}

fn valueToDiagnostic(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: json.Value) !void {
    switch (value) {
        .null => try output.appendSlice(allocator, "null"),
        .bool => |b| try output.appendSlice(allocator, if (b) "true" else "false"),
        .str => |s| {
            try output.append(allocator, '"');
            for (s) |c| {
                switch (c) {
                    '"' => try output.appendSlice(allocator, "\\\""),
                    '\\' => try output.appendSlice(allocator, "\\\\"),
                    '\n' => try output.appendSlice(allocator, "\\n"),
                    '\r' => try output.appendSlice(allocator, "\\r"),
                    '\t' => try output.appendSlice(allocator, "\\t"),
                    else => {
                        if (c < 0x20) {
                            try output.appendSlice(allocator, "\\u00");
                            const hex = "0123456789abcdef";
                            try output.append(allocator, hex[c >> 4]);
                            try output.append(allocator, hex[c & 0xF]);
                        } else {
                            try output.append(allocator, c);
                        }
                    },
                }
            }
            try output.append(allocator, '"');
        },
        .num => |n| try output.appendSlice(allocator, n.lexeme),
        .arr => |arr| {
            try output.append(allocator, '[');
            for (arr, 0..) |item, i| {
                if (i > 0) try output.appendSlice(allocator, ", ");
                try valueToDiagnostic(output, allocator, item);
            }
            try output.append(allocator, ']');
        },
        .obj => |obj| {
            try output.append(allocator, '{');
            for (obj, 0..) |m, i| {
                if (i > 0) try output.appendSlice(allocator, ", ");
                try output.append(allocator, '"');
                try output.appendSlice(allocator, m.k);
                try output.appendSlice(allocator, "\": ");
                try valueToDiagnostic(output, allocator, m.v);
            }
            try output.append(allocator, '}');
        },
    }
}

// =============================================================================
// Streaming Decoder
// =============================================================================

/// State for streaming CBOR decoder
pub const StreamingState = enum {
    /// Ready to receive data
    ready,
    /// Waiting for more data
    need_data,
    /// Decoding in progress
    decoding,
    /// Decoding completed successfully
    completed,
    /// Error occurred
    failed,
};

/// Result from streaming decode operation
pub const StreamingDecodeResult = union(enum) {
    /// Need more data to continue (minimum bytes needed)
    need_data: usize,
    /// Decoded a value
    value: json.Value,
    /// Error occurred
    err: CborError,
};

/// Streaming CBOR decoder for incremental decoding
///
/// It collects the bytes of one data item, however they arrive, and then
/// decodes the item like `Decoder`. `DecodeOptions.max_item_len` limits what an
/// incomplete item can occupy.
pub const StreamingDecoder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// Input buffer for streaming data
    buffer: std.ArrayList(u8),
    /// Start of the current item in the buffer
    pos: usize,
    /// Decode options
    options: DecodeOptions,
    /// Current state
    state: StreamingState,
    /// Total bytes consumed
    bytes_consumed: usize,
    /// How far the current item is known
    scan: Scan,

    /// Finds the end of an item without decoding it. It keeps its position, so
    /// that every byte is only looked at once.
    const Scan = struct {
        /// Where the next header in the buffer starts
        pos: usize = 0,
        /// Headers seen
        nodes: u32 = 0,
        /// For each open array, map, tag and chunked string the number of items
        /// it still lacks, or null if a break ends it
        open: std.ArrayList(?u64) = .empty,
    };

    const Progress = union(enum) {
        /// Bytes that are missing at least
        need_data: usize,
        /// The item ends at `scan.pos`
        complete,
        /// `Decoder` refuses the item at `scan.pos`
        malformed,
    };

    /// Initialize streaming decoder
    pub fn init(allocator: std.mem.Allocator, options: DecodeOptions) Self {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .pos = 0,
            .options = options,
            .state = .ready,
            .bytes_consumed = 0,
            .scan = .{},
        };
    }

    /// Clean up resources
    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
        self.scan.open.deinit(self.allocator);
    }

    /// Add data to the decoder buffer
    pub fn addData(self: *Self, data: []const u8) !void {
        self.compactBuffer();
        try self.buffer.appendSlice(self.allocator, data);
        if (self.state == .need_data) {
            self.state = .ready;
        }
    }

    /// Get the bytes that no returned value contains (for debugging)
    pub fn getBuffer(self: *Self) []const u8 {
        return self.buffer.items[self.pos..];
    }

    /// Get bytes consumed so far
    pub fn getBytesConsumed(self: *Self) usize {
        return self.bytes_consumed;
    }

    /// Reset the decoder for reuse
    pub fn reset(self: *Self) void {
        self.buffer.clearRetainingCapacity();
        self.pos = 0;
        self.bytes_consumed = 0;
        self.state = .ready;
        self.restartScan();
    }

    /// Decode the next value from the buffer
    ///
    /// After `error.OutOfMemory` it can be called again. Other errors are final
    /// until `reset`.
    pub fn decodeNext(self: *Self) StreamingDecodeResult {
        if (self.state == .failed) {
            return .{ .err = error.InvalidMajorType };
        }
        self.state = .decoding;

        const value = self.nextValue() catch |err| {
            self.state = if (err == error.OutOfMemory) .ready else .failed;
            return .{ .err = err };
        } orelse {
            self.state = .need_data;
            return .{ .need_data = self.missing() };
        };

        self.bytes_consumed += self.scan.pos - self.pos;
        self.pos = self.scan.pos;
        self.restartScan();
        self.state = .completed;
        return .{ .value = value };
    }

    /// The next value, or null if its bytes are not complete.
    fn nextValue(self: *Self) CborError!?json.Value {
        const end = switch (try self.scanItem()) {
            .need_data => |count| {
                if (self.itemLen(self.buffer.items.len) + count > self.options.max_item_len) return error.ItemTooLong;
                return null;
            },
            .complete => self.scan.pos,
            .malformed => self.buffer.items.len,
        };
        if (self.itemLen(self.scan.pos) > self.options.max_item_len) return error.ItemTooLong;
        var decoder = Decoder.init(self.allocator, self.buffer.items[self.pos..end], self.options);
        return try decoder.decode();
    }

    fn missing(self: *Self) usize {
        const progress = self.scanItem() catch return 1;
        return if (progress == .need_data) progress.need_data else 1;
    }

    fn itemLen(self: *const Self, end: usize) usize {
        return end - self.pos;
    }

    /// Look at the headers from `scan.pos` on.
    fn scanItem(self: *Self) error{OutOfMemory}!Progress {
        const data = self.buffer.items;
        const scan = &self.scan;
        while (true) {
            while (scan.open.getLastOrNull()) |left| {
                if (left == null or left.? > 0) break;
                _ = scan.open.pop();
            }
            if (scan.nodes > 0 and scan.open.items.len == 0) return .complete;
            if (scan.nodes >= self.options.max_nodes) return .malformed;
            if (scan.pos >= data.len) return .{ .need_data = 1 };

            const initial = data[scan.pos];
            const innermost = scan.open.getLastOrNull();
            if (initial == 0xFF and innermost != null and innermost.? == null) {
                _ = scan.open.pop();
                scan.pos += 1;
                continue;
            }
            if (scan.open.items.len > self.options.max_depth) return .malformed;

            const major: MajorType = @enumFromInt(initial >> 5);
            const additional: u5 = @truncate(initial);
            const argument_len: usize = switch (additional) {
                0...23, 31 => 0,
                24...27 => @as(usize, 1) << @intCast(additional - 24),
                28...30 => return .malformed,
            };
            var end = scan.pos + 1 + argument_len;
            if (end > data.len) return .{ .need_data = end - data.len };
            // The number of items or bytes that follow, null up to a break
            const argument: ?u64 = switch (additional) {
                0...23 => additional,
                31 => null,
                else => std.mem.readVarInt(u64, data[scan.pos + 1 .. end], .big),
            };
            // Items inside of this one
            const inside: ?u64 = switch (major) {
                .unsigned_int, .negative_int, .simple_or_float => if (argument == null) return .malformed else 0,
                .tagged => if (argument == null) return .malformed else 1,
                .byte_string, .text_string => if (argument) |len| blk: {
                    if (len > self.options.max_string_len) return .malformed;
                    if (len > data.len - end) return .{ .need_data = @as(usize, @intCast(len)) - (data.len - end) };
                    end += @intCast(len);
                    break :blk 0;
                } else null,
                .array, .map => if (argument) |count| blk: {
                    if (count > self.options.max_nodes) return .malformed;
                    break :blk if (major == .map) 2 * count else count;
                } else null,
            };
            if (inside == null and !self.options.allow_indefinite) return .malformed;

            if (inside == null or inside.? > 0) try scan.open.ensureUnusedCapacity(self.allocator, 1);
            if (innermost) |left| {
                if (left) |count| scan.open.items[scan.open.items.len - 1] = count - 1;
            }
            if (inside == null or inside.? > 0) scan.open.appendAssumeCapacity(inside);
            scan.pos = end;
            scan.nodes += 1;
        }
    }

    fn restartScan(self: *Self) void {
        self.scan.pos = self.pos;
        self.scan.nodes = 0;
        self.scan.open.clearRetainingCapacity();
    }

    /// Remove consumed bytes once they are half of the buffer, which keeps the
    /// cost linear.
    fn compactBuffer(self: *Self) void {
        const unread = self.buffer.items.len - self.pos;
        if (self.pos == 0 or unread > self.pos) return;
        std.mem.copyForwards(u8, self.buffer.items[0..unread], self.buffer.items[self.pos..]);
        self.buffer.shrinkRetainingCapacity(unread);
        self.scan.pos -= self.pos;
        self.pos = 0;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "encode unsigned integers" {
    const allocator = std.testing.allocator;

    // Small integers (0-23)
    {
        const value = json.Value{ .num = .{ .lexeme = "0", .sign = 1, .digits = "0", .exp10 = 0 } };
        const cbor = try encode(allocator, value, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(usize, 1), cbor.len);
        try std.testing.expectEqual(@as(u8, 0x00), cbor[0]);
    }

    {
        const value = json.Value{ .num = .{ .lexeme = "23", .sign = 1, .digits = "23", .exp10 = 0 } };
        const cbor = try encode(allocator, value, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(usize, 1), cbor.len);
        try std.testing.expectEqual(@as(u8, 0x17), cbor[0]);
    }

    // One-byte integer (24-255)
    {
        const value = json.Value{ .num = .{ .lexeme = "24", .sign = 1, .digits = "24", .exp10 = 0 } };
        const cbor = try encode(allocator, value, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(usize, 2), cbor.len);
        try std.testing.expectEqual(@as(u8, 0x18), cbor[0]);
        try std.testing.expectEqual(@as(u8, 24), cbor[1]);
    }
}

test "encode strings" {
    const allocator = std.testing.allocator;

    {
        const value = json.Value{ .str = "hello" };
        const cbor = try encode(allocator, value, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(usize, 6), cbor.len);
        try std.testing.expectEqual(@as(u8, 0x65), cbor[0]); // text string, length 5
        try std.testing.expectEqualStrings("hello", cbor[1..]);
    }
}

test "encode arrays" {
    const allocator = std.testing.allocator;

    var items = [_]json.Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
        .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } },
        .{ .num = .{ .lexeme = "3", .sign = 1, .digits = "3", .exp10 = 0 } },
    };

    const value = json.Value{ .arr = &items };
    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    try std.testing.expectEqual(@as(u8, 0x83), cbor[0]); // array, 3 items
    try std.testing.expectEqual(@as(u8, 0x01), cbor[1]); // 1
    try std.testing.expectEqual(@as(u8, 0x02), cbor[2]); // 2
    try std.testing.expectEqual(@as(u8, 0x03), cbor[3]); // 3
}

test "encode objects" {
    const allocator = std.testing.allocator;

    var members = [_]json.Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };

    const value = json.Value{ .obj = &members };
    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    try std.testing.expectEqual(@as(u8, 0xA1), cbor[0]); // map, 1 pair
}

test "encode booleans and null" {
    const allocator = std.testing.allocator;

    {
        const cbor = try encode(allocator, .{ .bool = true }, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(u8, 0xF5), cbor[0]); // true
    }

    {
        const cbor = try encode(allocator, .{ .bool = false }, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(u8, 0xF4), cbor[0]); // false
    }

    {
        const cbor = try encode(allocator, .null, .{});
        defer allocator.free(cbor);
        try std.testing.expectEqual(@as(u8, 0xF6), cbor[0]); // null
    }
}

test "decode unsigned integers" {
    const allocator = std.testing.allocator;

    // 0
    {
        const data = [_]u8{0x00};
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqualStrings("0", value.num.lexeme);
    }

    // 23
    {
        const data = [_]u8{0x17};
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqualStrings("23", value.num.lexeme);
    }

    // 24
    {
        const data = [_]u8{ 0x18, 24 };
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqualStrings("24", value.num.lexeme);
    }
}

test "decode strings" {
    const allocator = std.testing.allocator;

    const data = [_]u8{ 0x65, 'h', 'e', 'l', 'l', 'o' };
    const value = try decode(allocator, &data, .{});
    defer free(allocator, value);

    try std.testing.expect(value == .str);
    try std.testing.expectEqualStrings("hello", value.str);
}

test "decode arrays" {
    const allocator = std.testing.allocator;

    const data = [_]u8{ 0x83, 0x01, 0x02, 0x03 };
    const value = try decode(allocator, &data, .{});
    defer free(allocator, value);

    try std.testing.expect(value == .arr);
    try std.testing.expectEqual(@as(usize, 3), value.arr.len);
}

test "decode booleans and null" {
    const allocator = std.testing.allocator;

    {
        const data = [_]u8{0xF5};
        const value = try decode(allocator, &data, .{});
        try std.testing.expect(value == .bool);
        try std.testing.expect(value.bool == true);
    }

    {
        const data = [_]u8{0xF4};
        const value = try decode(allocator, &data, .{});
        try std.testing.expect(value == .bool);
        try std.testing.expect(value.bool == false);
    }

    {
        const data = [_]u8{0xF6};
        const value = try decode(allocator, &data, .{});
        try std.testing.expect(value == .null);
    }
}

test "round-trip" {
    const allocator = std.testing.allocator;

    var members = [_]json.Member{
        .{ .k = "name", .v = .{ .str = "Alice" } },
        .{ .k = "age", .v = .{ .num = .{ .lexeme = "30", .sign = 1, .digits = "30", .exp10 = 0 } } },
        .{ .k = "active", .v = .{ .bool = true } },
    };

    const original = json.Value{ .obj = &members };

    const cbor = try encode(allocator, original, .{});
    defer allocator.free(cbor);

    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .obj);
    try std.testing.expectEqual(@as(usize, 3), decoded.obj.len);
}

test "canonical encoding" {
    const allocator = std.testing.allocator;

    var members = [_]json.Member{
        .{ .k = "bb", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
        .{ .k = "aaa", .v = .{ .num = .{ .lexeme = "3", .sign = 1, .digits = "3", .exp10 = 0 } } },
    };

    const value = json.Value{ .obj = &members };
    const cbor = try encode(allocator, value, .{ .canonical = true });
    defer allocator.free(cbor);

    // Canonical order: "a" (len 1), "bb" (len 2), "aaa" (len 3)
    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .obj);
    try std.testing.expectEqualStrings("a", decoded.obj[0].k);
    try std.testing.expectEqualStrings("bb", decoded.obj[1].k);
    try std.testing.expectEqualStrings("aaa", decoded.obj[2].k);
}

test "StreamingDecoder simple values" {
    const allocator = std.testing.allocator;

    // Test integer streaming
    {
        var decoder = StreamingDecoder.init(allocator, .{});
        defer decoder.deinit();

        // CBOR for integer 42 (0x18 0x2a)
        try decoder.addData(&[_]u8{ 0x18, 0x2a });

        const result = decoder.decodeNext();
        try std.testing.expect(result == .value);
        defer free(allocator, result.value);

        try std.testing.expect(result.value == .num);
    }

    // Test need_data handling
    {
        var decoder = StreamingDecoder.init(allocator, .{});
        defer decoder.deinit();

        // Only send header, not the value
        try decoder.addData(&[_]u8{0x18}); // Need 1 more byte

        const result = decoder.decodeNext();
        try std.testing.expect(result == .need_data);
    }
}

test "StreamingDecoder array" {
    const allocator = std.testing.allocator;

    var decoder = StreamingDecoder.init(allocator, .{});
    defer decoder.deinit();

    // CBOR for [1, 2, 3]: 0x83 0x01 0x02 0x03
    try decoder.addData(&[_]u8{ 0x83, 0x01, 0x02, 0x03 });

    const result = decoder.decodeNext();
    try std.testing.expect(result == .value);
    defer free(allocator, result.value);

    try std.testing.expect(result.value == .arr);
    try std.testing.expectEqual(@as(usize, 3), result.value.arr.len);
}

test "StreamingDecoder incremental" {
    const allocator = std.testing.allocator;

    var decoder = StreamingDecoder.init(allocator, .{});
    defer decoder.deinit();

    // CBOR for [1, 2] - send byte by byte
    // 0x82 0x01 0x02

    // First byte: array of 2 elements
    try decoder.addData(&[_]u8{0x82});
    var result = decoder.decodeNext();
    try std.testing.expect(result == .need_data);

    // Add first element
    try decoder.addData(&[_]u8{0x01});
    result = decoder.decodeNext();
    try std.testing.expect(result == .need_data);

    // Add second element - should complete
    try decoder.addData(&[_]u8{0x02});
    result = decoder.decodeNext();
    try std.testing.expect(result == .value);
    defer free(allocator, result.value);

    try std.testing.expect(result.value == .arr);
    try std.testing.expectEqual(@as(usize, 2), result.value.arr.len);
}

// =============================================================================
// Edge Case Tests
// =============================================================================

test "encode/decode empty string" {
    const allocator = std.testing.allocator;

    const value = json.Value{ .str = "" };
    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .str);
    try std.testing.expectEqualStrings("", decoded.str);
}

test "encode/decode nested empty containers" {
    const allocator = std.testing.allocator;

    // [[[]]]
    var inner_arr = [_]json.Value{};
    var mid_arr = [_]json.Value{.{ .arr = &inner_arr }};
    var outer_arr = [_]json.Value{.{ .arr = &mid_arr }};
    const value = json.Value{ .arr = &outer_arr };

    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .arr);
    try std.testing.expectEqual(@as(usize, 1), decoded.arr.len);
    try std.testing.expect(decoded.arr[0] == .arr);
}

test "encode/decode negative integers" {
    const allocator = std.testing.allocator;

    const value = json.Value{ .num = .{
        .lexeme = "-1",
        .sign = -1,
        .digits = "1",
        .exp10 = 0,
    } };

    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .num);
    try std.testing.expectEqual(@as(i8, -1), decoded.num.sign);
}

test "encode/decode unicode strings" {
    const allocator = std.testing.allocator;

    const value = json.Value{ .str = "日本語 🎉 emoji" };
    const cbor = try encode(allocator, value, .{});
    defer allocator.free(cbor);

    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .str);
    try std.testing.expectEqualStrings("日本語 🎉 emoji", decoded.str);
}

test "decode half-precision float" {
    const allocator = std.testing.allocator;

    // CBOR for half-precision 1.5: 0xf9 0x3e 0x00
    const cbor = &[_]u8{ 0xf9, 0x3e, 0x00 };
    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .num);
}

test "decode single-precision float" {
    const allocator = std.testing.allocator;

    // CBOR for single-precision 3.14: 0xfa followed by IEEE 754 bytes
    const cbor = &[_]u8{ 0xfa, 0x40, 0x48, 0xf5, 0xc3 };
    const decoded = try decode(allocator, cbor, .{});
    defer free(allocator, decoded);

    try std.testing.expect(decoded == .num);
}

test "encode with self-describe tag" {
    const allocator = std.testing.allocator;

    const value = json.Value{ .null = {} };
    const cbor = try encode(allocator, value, .{ .self_describe = true });
    defer allocator.free(cbor);

    // Should start with tag 55799 (0xd9 0xd9 0xf7)
    try std.testing.expect(cbor.len >= 3);
    try std.testing.expectEqual(@as(u8, 0xd9), cbor[0]);
}

// =============================================================================
// Security / DoS Regression Tests
// =============================================================================

// ASR-004: A definite-length array/map header may declare a count up to ~2^64.
// The decoder must reject a count that exceeds what the remaining input could
// possibly supply, BEFORE attempting any allocation proportional to that count.
// These payloads are only 5 bytes but claim ~100M elements; with the budget
// check they return error.InvalidLength promptly and allocate nothing.

test "ASR-004: array header claiming huge count with too few bytes errors" {
    const allocator = std.testing.allocator;

    // 0x9a = array, additional 26 (u32 count follows). 0x06000000 = 100663296.
    const data = [_]u8{ 0x9a, 0x06, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidLength, decode(allocator, &data, .{}));
}

test "ASR-004: map header claiming huge count with too few bytes errors" {
    const allocator = std.testing.allocator;

    // 0xba = map, additional 26 (u32 count follows). 0x06000000 = 100663296 pairs.
    const data = [_]u8{ 0xba, 0x06, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidLength, decode(allocator, &data, .{}));
}

test "ASR-004: array header with 64-bit count beyond input errors" {
    const allocator = std.testing.allocator;

    // 0x9b = array, additional 27 (u64 count follows). Count = 2^63.
    const data = [_]u8{ 0x9b, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidLength, decode(allocator, &data, .{}));
}

test "ASR-004: map count larger than half remaining bytes errors" {
    const allocator = std.testing.allocator;

    // 0xb8 = map, additional 24 (1-byte count). Count = 3 pairs = needs >=6 bytes,
    // but only 2 follow. A map pair needs >=2 bytes so 3 > 2/2 is rejected.
    const data = [_]u8{ 0xb8, 0x03, 0x01, 0x02 };
    try std.testing.expectError(error.InvalidLength, decode(allocator, &data, .{}));
}

test "ASR-004: valid definite-length array/map still decode" {
    const allocator = std.testing.allocator;

    // Array [1,2,3]: header claims 3, exactly 3 bytes follow.
    {
        const data = [_]u8{ 0x83, 0x01, 0x02, 0x03 };
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .arr);
        try std.testing.expectEqual(@as(usize, 3), value.arr.len);
    }
    // Map {"a":1}: 0xa1, "a" (0x61 0x61), 1 (0x01).
    {
        const data = [_]u8{ 0xa1, 0x61, 0x61, 0x01 };
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .obj);
        try std.testing.expectEqual(@as(usize, 1), value.obj.len);
        try std.testing.expectEqualStrings("a", value.obj[0].k);
    }
}

// ASR-012: A definite-length array/map that decodes several valid entries and
// then hits a malformed one must free everything already decoded -- no leak.
// std.testing.allocator fails the test on any leak.

test "ASR-012: array with valid entries then malformed errors without leak" {
    const allocator = std.testing.allocator;

    // Array of 3: "aa" (0x62 0x61 0x61), "bb" (0x62 0x62 0x62), then a truncated
    // string header (0x62 claims 2 bytes but none follow) -> UnexpectedEof.
    const data = [_]u8{ 0x83, 0x62, 0x61, 0x61, 0x62, 0x62, 0x62, 0x62 };
    try std.testing.expectError(error.UnexpectedEof, decode(allocator, &data, .{}));
}

test "ASR-012: map with valid entries then malformed value errors without leak" {
    const allocator = std.testing.allocator;

    // Map of 2: key "a"(0x61 0x61) -> val "x"(0x61 0x78), then key "b"(0x61 0x62)
    // -> truncated string value (0x62 claims 2 bytes but only 1 follows).
    // The decoded first member, the second member's key, and the partial value
    // must all be freed on error.
    const data = [_]u8{ 0xa2, 0x61, 0x61, 0x61, 0x78, 0x61, 0x62, 0x62, 0x63 };
    try std.testing.expectError(error.UnexpectedEof, decode(allocator, &data, .{}));
}

test "ASR-012: map with non-string key after valid entry errors without leak" {
    const allocator = std.testing.allocator;

    // Map of 2: "a":1 valid, then an integer key (0x02) which is invalid for a
    // JSON object key. The already-decoded member must be freed.
    const data = [_]u8{ 0xa2, 0x61, 0x61, 0x01, 0x02, 0x03 };
    try std.testing.expectError(error.InvalidMajorType, decode(allocator, &data, .{}));
}

// ASR-018: Non-wrapping bounds check. A string header claiming a count that
// would overflow pos+count must report UnexpectedEof rather than wrapping.
// Configure a large max_string_len so the count passes the StringTooLong gate
// and reaches readBytes, exercising the non-wrapping form `count > len - pos`.

test "ASR-018: huge string length does not wrap bounds check" {
    const allocator = std.testing.allocator;

    // 0x5b = byte string, additional 27 (u64 length). Length = 2^63, far beyond
    // the 8 bytes of input. With max_string_len raised, this reaches readBytes
    // and must error (UnexpectedEof), not wrap pos+count.
    const data = [_]u8{ 0x5b, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectError(
        error.UnexpectedEof,
        decode(allocator, &data, .{ .max_string_len = std.math.maxInt(usize) }),
    );
}

// QUAL-017: The streaming and non-streaming decoders must produce equivalent
// output for the same bytes. Previously the streaming decoder omitted the
// simple-value case 24 and the NaN/Infinity special-casing.

fn decodeStreamingOne(allocator: std.mem.Allocator, data: []const u8) !json.Value {
    var decoder = StreamingDecoder.init(allocator, .{});
    defer decoder.deinit();
    try decoder.addData(data);
    const result = decoder.decodeNext();
    return switch (result) {
        .value => |v| v,
        .err => |e| e,
        .need_data => error.UnexpectedEof,
    };
}

fn expectDecodersEquivalent(data: []const u8) !void {
    const allocator = std.testing.allocator;

    const a = try decode(allocator, data, .{});
    defer free(allocator, a);

    const b = try decodeStreamingOne(allocator, data);
    defer free(allocator, b);

    try std.testing.expect(a.eql(b));
}

test "QUAL-017: decoders agree on half/single/double floats" {
    // Half-precision 1.5: 0xf9 0x3e 0x00
    try expectDecodersEquivalent(&[_]u8{ 0xf9, 0x3e, 0x00 });
    // Single-precision 3.14: 0xfa 0x40 0x48 0xf5 0xc3
    try expectDecodersEquivalent(&[_]u8{ 0xfa, 0x40, 0x48, 0xf5, 0xc3 });
    // Double-precision 1.1: 0xfb 0x3f 0xf1 0x99 0x99 0x99 0x99 0x99 0x9a
    try expectDecodersEquivalent(&[_]u8{ 0xfb, 0x3f, 0xf1, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9a });
}

test "QUAL-017: decoders agree on simple-value 24 (null/undefined)" {
    const allocator = std.testing.allocator;

    // 0xf8 0x16 = simple value 22 (null) encoded via the 1-byte form.
    const null_bytes = [_]u8{ 0xf8, 0x16 };
    try expectDecodersEquivalent(&null_bytes);

    const v = try decodeStreamingOne(allocator, &null_bytes);
    defer free(allocator, v);
    try std.testing.expect(v == .null);

    // 0xf8 0x17 = simple value 23 (undefined -> null).
    try expectDecodersEquivalent(&[_]u8{ 0xf8, 0x17 });
}

// NEW-001: Stack-overflow DoS on untrusted input. The depth cap is enforced in
// decodeValue, but the increment used to live only in decodeArray/decodeMap, so
// recursive paths that re-enter decodeValue without going through a container --
// tagged values (major type 6) and the chunks of indefinite-length byte/text
// strings -- bypassed the cap and recursed until the native stack overflowed
// (an uncatchable SIGABRT/SIGSEGV in Debug, ReleaseSafe and ReleaseFast).
//
// Fix: in the non-streaming Decoder the cap check + increment now live in
// decodeValue itself, so every recursion is counted exactly once. In the
// iterative StreamingDecoder the cap stays in decodeValue and the one
// native-stack recursion (decodeTagged) now counts depth. Additionally, per
// RFC 8949 3.2.3, indefinite-length string chunks that are not definite-length
// strings of the matching major type are rejected (error.InvalidString). These
// tests assert the abusive payloads now return a recoverable error rather than
// aborting the process, and that the observable container depth limit is
// unchanged.

test "NEW-001: nested array depth limit is unchanged (control)" {
    const allocator = std.testing.allocator;

    // A chain of N single-element definite arrays (0x81) wrapping a 0x00 value.
    // With max_depth = M the innermost value's decodeValue is entered at depth N,
    // so it succeeds for N <= M and fails (NestingTooDeep) for N == M + 1. This
    // boundary must hold identically before and after moving the depth accounting.
    const max_depth: u16 = 4;

    // Exactly max_depth nested arrays -> decodes fine.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendNTimes(allocator, 0x81, max_depth);
        try buf.append(allocator, 0x00);

        const value = try decode(allocator, buf.items, .{ .max_depth = max_depth });
        defer free(allocator, value);
        try std.testing.expect(value == .arr);
    }

    // One level deeper -> NestingTooDeep, no crash.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendNTimes(allocator, 0x81, max_depth + 1);
        try buf.append(allocator, 0x00);

        try std.testing.expectError(
            error.NestingTooDeep,
            decode(allocator, buf.items, .{ .max_depth = max_depth }),
        );
    }

    // Indefinite-array depth is still counted too (the original working control).
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendNTimes(allocator, 0x9f, max_depth + 2); // open N indefinite arrays
        try buf.appendNTimes(allocator, 0xff, max_depth + 2); // close them
        try std.testing.expectError(
            error.NestingTooDeep,
            decode(allocator, buf.items, .{ .max_depth = max_depth, .allow_indefinite = true }),
        );
    }
}

test "NEW-001: deep tag chain returns NestingTooDeep, not a crash" {
    const allocator = std.testing.allocator;

    const max_depth: u16 = 8;

    // A chain of (max_depth + 2) tag(0) bytes (0xc0) wrapping a small value.
    // Before the fix, decodeTagged re-entered decodeValue without counting
    // depth, so this recursed until the stack overflowed. Now each tag counts.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendNTimes(allocator, 0xc0, max_depth + 2);
    try buf.append(allocator, 0x00);

    try std.testing.expectError(
        error.NestingTooDeep,
        decode(allocator, buf.items, .{ .max_depth = max_depth }),
    );
}

test "NEW-001: deep streaming tag chain returns NestingTooDeep, not a crash" {
    const allocator = std.testing.allocator;

    const max_depth: u16 = 8;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendNTimes(allocator, 0xc0, max_depth + 2);
    try buf.append(allocator, 0x00);

    var decoder = StreamingDecoder.init(allocator, .{ .max_depth = max_depth });
    defer decoder.deinit();
    try decoder.addData(buf.items);

    const result = decoder.decodeNext();
    try std.testing.expect(result == .err);
    try std.testing.expectEqual(error.NestingTooDeep, result.err);
}

test "NEW-001: nested indefinite byte string is rejected, not a crash" {
    const allocator = std.testing.allocator;

    // RFC 8949 3.2.3: the chunks of an indefinite-length string must themselves
    // be definite-length strings of the same major type. A chunk that is itself
    // an indefinite-length byte string (0x5f) is malformed and -- before the fix
    // -- recursed without counting depth. Both the RFC check and the depth cap
    // now stop it.
    {
        // Outer indefinite byte string, then a nested indefinite byte string.
        const data = [_]u8{ 0x5f, 0x5f, 0xff, 0xff };
        try std.testing.expectError(
            error.InvalidString,
            decode(allocator, &data, .{ .allow_indefinite = true }),
        );
    }

    // A long chain of nested indefinite byte strings (the DoS payload shape) is
    // also rejected promptly rather than overflowing the stack.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendNTimes(allocator, 0x5f, 16);
        try std.testing.expectError(
            error.InvalidString,
            decode(allocator, buf.items, .{ .max_depth = 8, .allow_indefinite = true }),
        );
    }
}

test "NEW-001: nested indefinite text string is rejected, not a crash" {
    const allocator = std.testing.allocator;

    {
        // Outer indefinite text string, then a nested indefinite text string.
        const data = [_]u8{ 0x7f, 0x7f, 0xff, 0xff };
        try std.testing.expectError(
            error.InvalidString,
            decode(allocator, &data, .{ .allow_indefinite = true }),
        );
    }

    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendNTimes(allocator, 0x7f, 16);
        try std.testing.expectError(
            error.InvalidString,
            decode(allocator, buf.items, .{ .max_depth = 8, .allow_indefinite = true }),
        );
    }
}

test "NEW-001: valid tagged values and indefinite strings still decode" {
    const allocator = std.testing.allocator;

    // Tag 0 (standard date/time) wrapping a text string "2013-03-21T20:04:00Z".
    {
        const data = [_]u8{
            0xc0, 0x74, '2', '0', '1', '3', '-', '0', '3', '-',
            '2',  '1',  'T', '2', '0', ':', '0', '4', ':', '0',
            '0',  'Z',
        };
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .str);
        try std.testing.expectEqualStrings("2013-03-21T20:04:00Z", value.str);
    }

    // Tag 2 (positive bignum) wrapping a 2-byte byte string.
    {
        const data = [_]u8{ 0xc2, 0x42, 0x01, 0x00 };
        const value = try decode(allocator, &data, .{});
        defer free(allocator, value);
        try std.testing.expect(value == .str); // byte string -> base64
    }

    // Valid indefinite-length text string with two definite-length chunks:
    // 0x7f, "Hello"(0x65 ...), "World"(0x65 ...), 0xff -> "HelloWorld".
    {
        const data = [_]u8{
            0x7f, 0x65, 'H', 'e', 'l', 'l', 'o',
            0x65, 'W',  'o', 'r', 'l', 'd', 0xff,
        };
        const value = try decode(allocator, &data, .{ .allow_indefinite = true });
        defer free(allocator, value);
        try std.testing.expect(value == .str);
        try std.testing.expectEqualStrings("HelloWorld", value.str);
    }

    // Valid indefinite-length byte string with two definite-length chunks.
    {
        const data = [_]u8{ 0x5f, 0x42, 0x01, 0x02, 0x43, 0x03, 0x04, 0x05, 0xff };
        const value = try decode(allocator, &data, .{ .allow_indefinite = true });
        defer free(allocator, value);
        try std.testing.expect(value == .str); // base64-joined chunks
    }
}

test "encode integers over the whole CBOR range" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "-1", "\x20" },
        .{ "-9223372036854775807", "\x3b\x7f\xff\xff\xff\xff\xff\xff\xfe" },
        .{ "-9223372036854775808", "\x3b\x7f\xff\xff\xff\xff\xff\xff\xff" },
        .{ "-9223372036854775809", "\x3b\x80\x00\x00\x00\x00\x00\x00\x00" },
        .{ "-18446744073709551616", "\x3b\xff\xff\xff\xff\xff\xff\xff\xff" },
        .{ "18446744073709551615", "\x1b\xff\xff\xff\xff\xff\xff\xff\xff" },
    };
    for (cases) |case| {
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, case[0], .{}, &err);
        defer doc.deinit();
        const bytes = try encode(allocator, doc.root, .{});
        defer allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, case[1], bytes);
    }
}

fn decodeBoth(data: []const u8) ![2]json.Value {
    const whole = try decode(std.testing.allocator, data, .{});
    errdefer free(std.testing.allocator, whole);
    return .{ whole, try decodeStreamingOne(std.testing.allocator, data) };
}

test "decoded numbers equal parsed ones" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\x00", "0" },
        .{ "\x18\x64", "100" },
        .{ "\x39\x03\xe7", "-1000" },
        .{ "\xf9\x3e\x00", "1.5" },
        .{ "\xf9\xbe\x00", "-1.5" },
        .{ "\xf9\x80\x00", "0" },
        .{ "\xf9\x49\x00", "10.0" },
        .{ "\xfb\x7e\x37\xe4\x3c\x88\x00\x75\x9c", "1e300" },
        .{ "\xfb\x00\x00\x00\x00\x00\x00\x00\x01", "5e-324" },
    };
    for (cases) |case| {
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, case[1], .{}, &err);
        defer doc.deinit();
        const three: json.Number = .{ .lexeme = "3", .sign = 1, .digits = "3", .exp10 = 0 };
        for (try decodeBoth(case[0])) |value| {
            defer free(allocator, value);
            try std.testing.expect(value.eql(doc.root) and doc.root.eql(value));
            for (value.num.digits) |c| try std.testing.expect(std.ascii.isDigit(c));
            try std.testing.expectEqual(doc.root.num.isInteger(), value.num.isInteger());
            try std.testing.expectEqual(doc.root.num.isMultipleOf(three), value.num.isMultipleOf(three));
        }
    }
}

test "NaN and infinity are refused or become null" {
    for ([_][]const u8{ "\xf9\x7e\x00", "\xf9\x7c\x00", "\xf9\xfc\x00", "\xfb\x7f\xf0\x00\x00\x00\x00\x00\x00" }) |data| {
        try std.testing.expectError(error.InvalidFloat, decode(std.testing.allocator, data, .{}));
        try std.testing.expectError(error.InvalidFloat, decodeStreamingOne(std.testing.allocator, data));
        const value = try decode(std.testing.allocator, data, .{ .non_finite_as_null = true });
        try std.testing.expect(value == .null);
    }
}

test "nested headers do not reserve memory for missing items" {
    for ([_]u8{ 0x9a, 0xba }) |header| {
        var data = [_]u8{0x60} ** 2000; // empty text strings, valid as items and as keys
        for (0..200) |i| {
            data[i * 6 ..][0..6].* = if (header == 0xba)
                .{ 0x60, header, 0, 0, 0, 0 } // the key of the map around it
            else
                .{ 0xc0, header, 0, 0, 0, 0 };
            const left: u32 = @intCast(data.len - (i * 6 + 6));
            std.mem.writeInt(u32, data[i * 6 + 2 ..][0..4], if (header == 0xba) left / 2 else left, .big);
        }
        const start: usize = if (header == 0xba) 1 else 0;
        const memory = try std.testing.allocator.alloc(u8, 1 << 20);
        defer std.testing.allocator.free(memory);
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        try std.testing.expectError(error.UnexpectedEof, decode(fixed.allocator(), data[start..], .{ .max_depth = 1000 }));
    }
}

test "max_nodes counts keys, values and tags" {
    const data = "\x82\xa1\x61\x61\x01\xc0\x02"; // [{"a": 1}, 0(2)]
    const value = try decode(std.testing.allocator, data, .{ .max_nodes = 6 });
    free(std.testing.allocator, value);
    try std.testing.expectError(error.NodeLimit, decode(std.testing.allocator, data, .{ .max_nodes = 5 }));
}

/// Items and streams of items, valid and not
const stream_corpus = [_][]const u8{
    "\x19\x01\x00",                              "\x63abc",                                 "\x82\x81\x01\x02",                     "\x81\x81\x81\x81\x80", "\x00",
    "\x9f\x01\x9f\x02\xff\xbf\x61a\x80\xff\xff", "\xa2\x61a\xa1\x61b\x82\x01\x02\x61c\xf6", "\xa0",                                 "\x80",                 "\x7f\x61a\x62bc\xff",
    "\x5f\x41a\xff",                             "\x7f\xff",                                "\x5f\xff",                             "\x9f\xff",             "\xbf\xff",
    "\xc1\x82\x01\xd9\xd9\xf7\x02",              "\x82\xc1\xc1\x01\x02",                    "\xfb\x3f\xf1\x99\x99\x99\x99\x99\x9a", "\xf9\x3e\x00",         "\xfa\x40\x48\xf5\xc3",
    "\xf8\x16",                                  "\x1b\xff\xff\xff\xff\xff\xff\xff\xff",    "\x3b\x7f\xff\xff\xff\xff\xff\xff\xff", "\x58\x03\xff\xff\xff",
    // malformed or refused
    "\x63\xf5\xf5\xf5",
    "\xbf\x61a\xff",                             "\xff",                                    "\x81\xff",                             "\x1c",                 "\x61\xff",
    "\xa1\x01\x02",                              "\x7f\x41a\xff",                           "\x5f\x5f\xff\xff",                     "\xf8\x18",             "\xf9\x7e\x00",
    "\x82\xf9\x7e\x00\x00",
};

fn expectStreamed(expected: CborError!json.Value, decoder: *StreamingDecoder) !void {
    const result = decoder.decodeNext();
    defer if (result == .value) free(std.testing.allocator, result.value);
    if (expected) |value| {
        try std.testing.expect(result == .value);
        try std.testing.expect(result.value.eql(value));
    } else |_| {
        try std.testing.expect(result == .err);
    }
}

test "streamed items do not depend on where the data is split" {
    const allocator = std.testing.allocator;
    for (stream_corpus) |item| {
        errdefer std.debug.print("item: {x}\n", .{item});
        const expected = decode(allocator, item, .{});
        defer if (expected) |value| free(allocator, value) else |_| {};
        for (1..item.len + 1) |chunk_len| {
            errdefer std.debug.print("chunks of {d}\n", .{chunk_len});
            var decoder = StreamingDecoder.init(allocator, .{});
            defer decoder.deinit();
            var chunks = std.mem.window(u8, item, chunk_len, chunk_len);
            while (chunks.next()) |chunk| {
                try decoder.addData(chunk);
                if (chunks.index != null) {
                    const result = decoder.decodeNext();
                    if (result == .err and std.meta.isError(expected)) break;
                    try std.testing.expect(result == .need_data);
                    try std.testing.expect(result.need_data > 0);
                }
            } else {
                try expectStreamed(expected, &decoder);
                if (expected) |_| {
                    try std.testing.expectEqual(item.len, decoder.getBytesConsumed());
                    try std.testing.expect(decoder.decodeNext() == .need_data);
                } else |_| {}
            }
        }
    }
}

test "streamed items follow each other" {
    const allocator = std.testing.allocator;
    var decoder = StreamingDecoder.init(allocator, .{});
    defer decoder.deinit();
    for (0..3) |_| {
        for (stream_corpus[0..20]) |item| try decoder.addData(item);
        for (stream_corpus[0..20]) |item| {
            const expected = try decode(allocator, item, .{});
            defer free(allocator, expected);
            try expectStreamed(expected, &decoder);
        }
        try std.testing.expect(decoder.decodeNext() == .need_data);
    }
}

test "a streamed item has a maximum length" {
    const allocator = std.testing.allocator;
    var decoder = StreamingDecoder.init(allocator, .{ .max_item_len = 4 });
    defer decoder.deinit();
    // Only an item counts, not what follows it.
    try decoder.addData("\x63abc\x83\x01\x02\x03\x01");
    for (0..3) |_| {
        const result = decoder.decodeNext();
        try std.testing.expect(result == .value);
        free(allocator, result.value);
    }
    // The header tells the length.
    try decoder.addData("\x64");
    try std.testing.expectEqual(error.ItemTooLong, decoder.decodeNext().err);
    try std.testing.expect(decoder.decodeNext() == .err);
    decoder.reset();
    try decoder.addData("\x9f\x01\x01");
    try std.testing.expect(decoder.decodeNext() == .need_data);
    try decoder.addData("\x01");
    try std.testing.expectEqual(error.ItemTooLong, decoder.decodeNext().err);
}

fn streamUnderTest(allocator: std.mem.Allocator) !void {
    var decoder = StreamingDecoder.init(allocator, .{});
    defer decoder.deinit();
    for (stream_corpus[0..20]) |item| try decoder.addData(item);
    var values: usize = 0;
    while (values < 20) switch (decoder.decodeNext()) {
        .value => |v| {
            free(allocator, v);
            values += 1;
        },
        .err => |err| return err,
        .need_data => return error.UnexpectedEof,
    };
}

test "decoders free everything when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, streamUnderTest, .{});
}

test "a key without a value is freed" {
    for ([_][]const u8{ "\xbf\x61a", "\xbf\x61a\xff", "\xbf\x7f\x61a\x61b\xff\xff", "\xa1\x61a\xff", "\xbf\x61a\x61b\x61c" }) |data| {
        errdefer std.debug.print("{x}\n", .{data});
        if (decode(std.testing.allocator, data, .{})) |value| {
            free(std.testing.allocator, value);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
