// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Streaming JSON Tokenizer
//!
//! Provides memory-efficient token-by-token JSON parsing without
//! building a full Value tree. Useful for large JSON documents
//! or when you only need to extract specific values.
//!
//! Features:
//! - Iterator-based API for streaming access
//! - Low memory overhead (no tree construction)
//! - Precise error location reporting
//! - Skip functionality for efficient value traversal

const std = @import("std");
const unicode = @import("unicode.zig");
const json = @import("json.zig");

/// Token types returned by the tokenizer
pub const TokenType = enum {
    object_start, // {
    object_end, // }
    array_start, // [
    array_end, // ]
    string, // "..."
    number, // numeric literal
    true_literal, // true
    false_literal, // false
    null_literal, // null
    colon, // :
    comma, // ,
    eof, // end of input
};

/// A single JSON token
pub const Token = struct {
    type: TokenType,
    /// For string tokens: the decoded string content (without quotes)
    /// For number tokens: the raw lexeme
    /// For other tokens: the literal characters
    bytes: []const u8,
    /// Line number (1-indexed). SEC-0024: `u64` so an attacker-controlled reader
    /// stream past 4 GiB cannot overflow the counter / panic on the offset cast.
    line: u64,
    /// Column number (1-indexed). SEC-0024: widened to `u64` (see `line`).
    col: u64,
    /// Byte offset in input. SEC-0024: `u64` so `@intCast(total_read)` on the
    /// reader path is a no-op widening on 64-bit instead of a checked-illegal
    /// `u32` truncation once the stream exceeds `maxInt(u32)`.
    offset: u64,
};

/// Tokenizer error codes
pub const TokenizerError = error{
    UnexpectedEof,
    UnexpectedToken,
    InvalidUtf8,
    InvalidString,
    InvalidEscape,
    InvalidSurrogate,
    InvalidNumber,
    /// Nesting depth exceeded `TokenizerOptions.max_depth` (SEC-0002): the
    /// streaming value readers return this instead of overflowing the stack.
    MaxDepthExceeded,
    OutOfMemory,
};

/// Tokenizer options
pub const TokenizerOptions = struct {
    /// Maximum nesting depth for skipValue
    max_depth: u16 = 256,
    /// Maximum string length to decode
    max_string_len: usize = 1024 * 1024,
};

/// Streaming JSON tokenizer
pub const Tokenizer = struct {
    input: []const u8,
    pos: usize,
    // SEC-0024: `u64` line/col counters (match the widened `Token` fields).
    line: u64,
    col: u64,
    opts: TokenizerOptions,
    /// Allocator for string decoding
    allocator: std.mem.Allocator,
    /// Temporary storage for decoded strings
    string_buffer: std.ArrayList(u8),
    /// Peeked token (if any)
    peeked: ?Token,

    /// Initialize a new tokenizer
    pub fn init(allocator: std.mem.Allocator, input: []const u8, opts: TokenizerOptions) Tokenizer {
        return .{
            .input = input,
            .pos = 0,
            .line = 1,
            .col = 1,
            .opts = opts,
            .allocator = allocator,
            .string_buffer = .empty,
            .peeked = null,
        };
    }

    /// Clean up tokenizer resources
    pub fn deinit(self: *Tokenizer) void {
        self.string_buffer.deinit(self.allocator);
    }

    /// Get the next token
    pub fn next(self: *Tokenizer) TokenizerError!Token {
        // Return peeked token if available
        if (self.peeked) |token| {
            self.peeked = null;
            return token;
        }

        self.skipWhitespace();

        if (self.pos >= self.input.len) {
            return Token{
                .type = .eof,
                .bytes = "",
                .line = self.line,
                .col = self.col,
                .offset = @intCast(self.pos),
            };
        }

        const start_line = self.line;
        const start_col = self.col;
        const start_pos = self.pos;
        const c = self.input[self.pos];

        return switch (c) {
            '{' => {
                self.advance();
                return Token{ .type = .object_start, .bytes = "{", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            '}' => {
                self.advance();
                return Token{ .type = .object_end, .bytes = "}", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            '[' => {
                self.advance();
                return Token{ .type = .array_start, .bytes = "[", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            ']' => {
                self.advance();
                return Token{ .type = .array_end, .bytes = "]", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            ':' => {
                self.advance();
                return Token{ .type = .colon, .bytes = ":", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            ',' => {
                self.advance();
                return Token{ .type = .comma, .bytes = ",", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
            },
            '"' => self.scanString(start_line, start_col, start_pos),
            't' => self.scanTrue(start_line, start_col, start_pos),
            'f' => self.scanFalse(start_line, start_col, start_pos),
            'n' => self.scanNull(start_line, start_col, start_pos),
            '-', '0'...'9' => self.scanNumber(start_line, start_col, start_pos),
            else => error.UnexpectedToken,
        };
    }

    /// Peek at the next token without consuming it
    pub fn peek(self: *Tokenizer) TokenizerError!Token {
        if (self.peeked) |token| {
            return token;
        }
        self.peeked = try self.next();
        return self.peeked.?;
    }

    /// Skip the current value without building it. SEC-0002: the skip is fully
    /// iterative (no native recursion) and the nesting `depth` is a `usize`
    /// checked against `opts.max_depth`, so neither the old `u16` counter
    /// overflow (panic at >65535) nor a stack overflow on deep input is
    /// reachable; over-deep input returns `error.MaxDepthExceeded`. QUAL-0038:
    /// the depth bound matches `readArray`/`readObject` — `depth` counts
    /// containers currently entered and over-deep input is rejected at the same
    /// boundary as `readValue` for the same `max_depth`.
    pub fn skipValue(self: *Tokenizer) TokenizerError!void {
        const token = try self.next();

        switch (token.type) {
            .object_start, .array_start => {
                // QUAL-0038: identical convention to `readArray`/`readObject` —
                // `depth` counts containers already entered; reject BEFORE
                // entering one more when `depth >= max_depth`. The outermost
                // container is entered at depth 0 (like `readValueDepth(.., 0)`),
                // so for a given `max_depth` `skipValue` and `readValue` accept
                // and reject exactly the same nesting.
                var depth: usize = 0;
                if (depth >= self.opts.max_depth) return error.MaxDepthExceeded;
                depth += 1; // entered the outermost container
                while (depth > 0) {
                    const t = try self.next();
                    switch (t.type) {
                        .object_start, .array_start => {
                            if (depth >= self.opts.max_depth) return error.MaxDepthExceeded;
                            depth += 1;
                        },
                        .object_end, .array_end => depth -= 1,
                        .eof => return error.UnexpectedEof,
                        else => {},
                    }
                }
            },
            .string, .number, .true_literal, .false_literal, .null_literal => {
                // Primitive values are already consumed
            },
            .eof => return error.UnexpectedEof,
            else => return error.UnexpectedToken,
        }
    }

    /// Reset the tokenizer to the beginning
    pub fn reset(self: *Tokenizer) void {
        self.pos = 0;
        self.line = 1;
        self.col = 1;
        self.peeked = null;
        self.string_buffer.clearRetainingCapacity();
    }

    // ========================================================================
    // Internal scanning functions
    // ========================================================================

    fn skipWhitespace(self: *Tokenizer) void {
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            switch (c) {
                ' ', '\t', '\r' => {
                    self.pos += 1;
                    self.col += 1;
                },
                '\n' => {
                    self.pos += 1;
                    self.line += 1;
                    self.col = 1;
                },
                else => break,
            }
        }
    }

    fn advance(self: *Tokenizer) void {
        if (self.pos < self.input.len) {
            if (self.input[self.pos] == '\n') {
                self.line += 1;
                self.col = 1;
            } else {
                self.col += 1;
            }
            self.pos += 1;
        }
    }

    fn scanString(self: *Tokenizer, start_line: u64, start_col: u64, start_pos: usize) TokenizerError!Token {
        self.advance(); // consume opening quote
        self.string_buffer.clearRetainingCapacity();

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];

            if (c == '"') {
                self.advance(); // consume closing quote
                return Token{
                    .type = .string,
                    .bytes = self.string_buffer.items,
                    .line = start_line,
                    .col = start_col,
                    .offset = @intCast(start_pos),
                };
            }

            if (c == '\\') {
                self.advance();
                if (self.pos >= self.input.len) return error.UnexpectedEof;

                const escaped = self.input[self.pos];
                switch (escaped) {
                    '"' => self.string_buffer.append(self.allocator, '"') catch return error.OutOfMemory,
                    '\\' => self.string_buffer.append(self.allocator, '\\') catch return error.OutOfMemory,
                    '/' => self.string_buffer.append(self.allocator, '/') catch return error.OutOfMemory,
                    'b' => self.string_buffer.append(self.allocator, 0x08) catch return error.OutOfMemory,
                    'f' => self.string_buffer.append(self.allocator, 0x0C) catch return error.OutOfMemory,
                    'n' => self.string_buffer.append(self.allocator, '\n') catch return error.OutOfMemory,
                    'r' => self.string_buffer.append(self.allocator, '\r') catch return error.OutOfMemory,
                    't' => self.string_buffer.append(self.allocator, '\t') catch return error.OutOfMemory,
                    'u' => {
                        // Parse unicode escape
                        const cp = self.parseUnicodeEscape() catch return error.InvalidEscape;
                        self.appendCodepoint(cp) catch return error.OutOfMemory;
                        continue; // parseUnicodeEscape already advanced
                    },
                    else => return error.InvalidEscape,
                }
                self.advance();
            } else if (c < 0x20) {
                // Control characters are not allowed in strings
                return error.InvalidString;
            } else if (c >= 0x80) {
                // UTF-8 multi-byte sequence
                const seq_len = unicode.utf8SeqLen(c) catch return error.InvalidUtf8;
                if (self.pos + seq_len > self.input.len) return error.InvalidUtf8;

                const seq = self.input[self.pos..][0..seq_len];
                _ = unicode.decodeUtf8(seq) catch return error.InvalidUtf8;

                self.string_buffer.appendSlice(self.allocator, seq) catch return error.OutOfMemory;
                self.pos += seq_len;
                self.col += 1;
            } else {
                self.string_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                self.advance();
            }
        }

        return error.UnexpectedEof;
    }

    fn parseUnicodeEscape(self: *Tokenizer) !u21 {
        self.advance(); // consume 'u'

        if (self.pos + 4 > self.input.len) return error.InvalidEscape;

        const hex = self.input[self.pos..][0..4];
        const cp1 = std.fmt.parseInt(u16, hex, 16) catch return error.InvalidEscape;
        self.pos += 4;
        self.col += 4;

        // Check for surrogate pair
        if (cp1 >= 0xD800 and cp1 <= 0xDBFF) {
            // High surrogate - expect low surrogate
            if (self.pos + 6 > self.input.len) return error.InvalidSurrogate;
            if (self.input[self.pos] != '\\' or self.input[self.pos + 1] != 'u') {
                return error.InvalidSurrogate;
            }
            self.pos += 2;
            self.col += 2;

            const hex2 = self.input[self.pos..][0..4];
            const cp2 = std.fmt.parseInt(u16, hex2, 16) catch return error.InvalidEscape;
            self.pos += 4;
            self.col += 4;

            if (cp2 < 0xDC00 or cp2 > 0xDFFF) {
                return error.InvalidSurrogate;
            }

            // Combine surrogate pair
            const high: u21 = cp1 - 0xD800;
            const low: u21 = cp2 - 0xDC00;
            return 0x10000 + (high << 10) + low;
        }

        if (cp1 >= 0xDC00 and cp1 <= 0xDFFF) {
            // Lone low surrogate
            return error.InvalidSurrogate;
        }

        return cp1;
    }

    fn appendCodepoint(self: *Tokenizer, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf8;
        try self.string_buffer.appendSlice(self.allocator, buf[0..len]);
    }

    fn scanTrue(self: *Tokenizer, start_line: u64, start_col: u64, start_pos: usize) TokenizerError!Token {
        if (self.pos + 4 > self.input.len) return error.UnexpectedEof;
        if (!std.mem.eql(u8, self.input[self.pos..][0..4], "true")) {
            return error.UnexpectedToken;
        }
        self.pos += 4;
        self.col += 4;
        return Token{
            .type = .true_literal,
            .bytes = "true",
            .line = start_line,
            .col = start_col,
            .offset = @intCast(start_pos),
        };
    }

    fn scanFalse(self: *Tokenizer, start_line: u64, start_col: u64, start_pos: usize) TokenizerError!Token {
        if (self.pos + 5 > self.input.len) return error.UnexpectedEof;
        if (!std.mem.eql(u8, self.input[self.pos..][0..5], "false")) {
            return error.UnexpectedToken;
        }
        self.pos += 5;
        self.col += 5;
        return Token{
            .type = .false_literal,
            .bytes = "false",
            .line = start_line,
            .col = start_col,
            .offset = @intCast(start_pos),
        };
    }

    fn scanNull(self: *Tokenizer, start_line: u64, start_col: u64, start_pos: usize) TokenizerError!Token {
        if (self.pos + 4 > self.input.len) return error.UnexpectedEof;
        if (!std.mem.eql(u8, self.input[self.pos..][0..4], "null")) {
            return error.UnexpectedToken;
        }
        self.pos += 4;
        self.col += 4;
        return Token{
            .type = .null_literal,
            .bytes = "null",
            .line = start_line,
            .col = start_col,
            .offset = @intCast(start_pos),
        };
    }

    fn scanNumber(self: *Tokenizer, start_line: u64, start_col: u64, start_pos: usize) TokenizerError!Token {
        const num_start = self.pos;

        // Optional minus sign
        if (self.pos < self.input.len and self.input[self.pos] == '-') {
            self.advance();
        }

        // Integer part
        if (self.pos >= self.input.len) return error.UnexpectedEof;

        if (self.input[self.pos] == '0') {
            self.advance();
            // Leading zero must be followed by . or end of number
        } else if (self.input[self.pos] >= '1' and self.input[self.pos] <= '9') {
            self.advance();
            while (self.pos < self.input.len and self.input[self.pos] >= '0' and self.input[self.pos] <= '9') {
                self.advance();
            }
        } else {
            return error.InvalidNumber;
        }

        // Optional fractional part
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.advance();
            if (self.pos >= self.input.len or self.input[self.pos] < '0' or self.input[self.pos] > '9') {
                return error.InvalidNumber;
            }
            while (self.pos < self.input.len and self.input[self.pos] >= '0' and self.input[self.pos] <= '9') {
                self.advance();
            }
        }

        // Optional exponent part
        if (self.pos < self.input.len and (self.input[self.pos] == 'e' or self.input[self.pos] == 'E')) {
            self.advance();
            if (self.pos < self.input.len and (self.input[self.pos] == '+' or self.input[self.pos] == '-')) {
                self.advance();
            }
            if (self.pos >= self.input.len or self.input[self.pos] < '0' or self.input[self.pos] > '9') {
                return error.InvalidNumber;
            }
            while (self.pos < self.input.len and self.input[self.pos] >= '0' and self.input[self.pos] <= '9') {
                self.advance();
            }
        }

        return Token{
            .type = .number,
            .bytes = self.input[num_start..self.pos],
            .line = start_line,
            .col = start_col,
            .offset = @intCast(start_pos),
        };
    }
};

// ============================================================================
// Streaming Value Reader
// ============================================================================

/// Read the next JSON value as a json.Value from the tokenizer
/// More memory-efficient for extracting specific values from large documents
/// Caller should call freeValue() when done with the returned value
pub fn readValue(tokenizer: *Tokenizer) TokenizerError!json.Value {
    return readValueDepth(tokenizer, 0);
}

/// Internal depth-tracking reader. `depth` counts the number of array/object
/// containers currently open. SEC-0002 / QUAL-0027: enforce
/// `options.max_depth` so deeply nested input returns an error instead of
/// overflowing the native stack.
fn readValueDepth(tokenizer: *Tokenizer, depth: u16) TokenizerError!json.Value {
    const token = try tokenizer.next();

    return switch (token.type) {
        .null_literal => .null,
        .true_literal => .{ .bool = true },
        .false_literal => .{ .bool = false },
        .string => .{ .str = tokenizer.allocator.dupe(u8, token.bytes) catch return error.OutOfMemory },
        .number => .{ .num = try parseNumberToken(tokenizer.allocator, token.bytes) },
        .array_start => try readArray(tokenizer, depth),
        .object_start => try readObject(tokenizer, depth),
        .eof => error.UnexpectedEof,
        else => error.UnexpectedToken,
    };
}

/// Free memory allocated by readValue
pub fn freeValue(allocator: std.mem.Allocator, value: json.Value) void {
    switch (value) {
        .null, .bool => {}, // no allocation
        // SEC-0014: `parseNumberToken` owns the digit buffer. SEC-0022:
        // `parseNumberToken` now also owns `lexeme` (a fresh dupe, never an
        // alias of the tokenizer's input or the reader's reused/freed
        // `number_buffer`), and `lexeme` and `digits` are two distinct
        // allocations, so both are freed exactly once here (no double-free).
        .num => |n| {
            if (n.lexeme.len > 0) allocator.free(n.lexeme);
            allocator.free(n.digits);
        },
        .str => |s| allocator.free(s),
        .arr => |arr| {
            for (arr) |item| {
                freeValue(allocator, item);
            }
            allocator.free(arr);
        },
        .obj => |obj| {
            for (obj) |m| {
                allocator.free(m.k);
                freeValue(allocator, m.v);
            }
            allocator.free(obj);
        },
    }
}

/// Parse a number lexeme into a normalized `Number`. The returned `lexeme` and
/// `digits` slices are BOTH owned by `allocator` and must be freed via
/// `freeValue`.
///
/// SEC-0014 / GAP-0001: build `digits` from the full mantissa (integer +
/// fraction) so the value matches the canonical parser. QUAL-0012 / SEC-0004:
/// accumulate the exponent with saturating arithmetic so a long exponent run
/// clamps to the i32 limit instead of overflowing and panicking. SEC-0022: dupe
/// `lexeme` into owned memory so the returned `Number` fully owns its bytes and
/// outlives the tokenizer — the reader path's `token.bytes` aliases the
/// `number_buffer` that is `clearRetainingCapacity()`'d on the next number and
/// `deinit`'d with the tokenizer, so a borrowed `lexeme` was a use-after-free.
fn parseNumberToken(allocator: std.mem.Allocator, lexeme: []const u8) TokenizerError!json.Number {
    var sign: i8 = 1;
    var start: usize = 0;

    if (lexeme.len > 0 and lexeme[0] == '-') {
        sign = -1;
        start = 1;
    }

    // Find integer and fraction parts
    var int_end = start;
    while (int_end < lexeme.len and lexeme[int_end] >= '0' and lexeme[int_end] <= '9') {
        int_end += 1;
    }

    var frac_start: usize = int_end;
    var frac_end: usize = int_end;
    if (int_end < lexeme.len and lexeme[int_end] == '.') {
        frac_start = int_end + 1;
        frac_end = frac_start;
        while (frac_end < lexeme.len and lexeme[frac_end] >= '0' and lexeme[frac_end] <= '9') {
            frac_end += 1;
        }
    }

    // Parse exponent (saturating accumulation; mirrors number.zig).
    var exp10: i32 = 0;
    var exp_idx = frac_end;
    if (exp_idx < lexeme.len and (lexeme[exp_idx] == 'e' or lexeme[exp_idx] == 'E')) {
        exp_idx += 1;
        var exp_sign: i32 = 1;
        if (exp_idx < lexeme.len and lexeme[exp_idx] == '-') {
            exp_sign = -1;
            exp_idx += 1;
        } else if (exp_idx < lexeme.len and lexeme[exp_idx] == '+') {
            exp_idx += 1;
        }
        var exp_val: i32 = 0;
        while (exp_idx < lexeme.len and lexeme[exp_idx] >= '0' and lexeme[exp_idx] <= '9') {
            const digit: i32 = @intCast(lexeme[exp_idx] - '0');
            exp_val = exp_val *| 10 +| digit;
            exp_idx += 1;
        }
        // Saturating negation keeps the magnitude inside the i32 range.
        exp10 = if (exp_sign < 0) 0 -| exp_val else exp_val;
    }

    // Adjust exponent for fraction digits (saturating: a multi-GB fractional
    // part must not overflow the i32 exponent).
    const frac_len = frac_end - frac_start;
    const frac_i32: i32 = std.math.cast(i32, frac_len) orelse std.math.maxInt(i32);
    exp10 -|= frac_i32;

    // Build the digit string from the full mantissa (integer ++ fraction
    // without the decimal point), then normalize leading/trailing zeros the
    // same way number.zig does so Number.compare agrees with the canonical
    // parser.
    var digits_buf: std.ArrayList(u8) = .empty;
    errdefer digits_buf.deinit(allocator);
    digits_buf.appendSlice(allocator, lexeme[start..int_end]) catch return error.OutOfMemory;
    if (frac_len > 0) {
        digits_buf.appendSlice(allocator, lexeme[frac_start..frac_end]) catch return error.OutOfMemory;
    }

    // Strip leading zeros (keep at least one digit); they don't affect exp10.
    var lz: usize = 0;
    while (lz + 1 < digits_buf.items.len and digits_buf.items[lz] == '0') {
        lz += 1;
    }
    // Strip trailing zeros (keep at least one digit); each bumps the exponent.
    var end: usize = digits_buf.items.len;
    while (end > lz + 1 and digits_buf.items[end - 1] == '0') {
        end -= 1;
        exp10 +|= 1;
    }

    const normalized = digits_buf.items[lz..end];

    // Special case: zero.
    if (normalized.len == 1 and normalized[0] == '0') {
        sign = 1;
        exp10 = 0;
    }

    // SEC-0022: own the lexeme bytes (a distinct allocation from `digits`).
    const owned_lexeme = allocator.dupe(u8, lexeme) catch return error.OutOfMemory;
    errdefer allocator.free(owned_lexeme);

    const digits = allocator.dupe(u8, normalized) catch return error.OutOfMemory;
    digits_buf.deinit(allocator);

    return .{
        .lexeme = owned_lexeme,
        .sign = sign,
        .digits = digits,
        .exp10 = exp10,
    };
}

fn readArray(tokenizer: *Tokenizer, depth: u16) TokenizerError!json.Value {
    if (depth >= tokenizer.opts.max_depth) return error.MaxDepthExceeded;
    const child_depth = depth + 1;

    var items: std.ArrayList(json.Value) = .empty;
    errdefer {
        for (items.items) |item| freeValue(tokenizer.allocator, item);
        items.deinit(tokenizer.allocator);
    }

    while (true) {
        const peek_token = try tokenizer.peek();
        if (peek_token.type == .array_end) {
            _ = try tokenizer.next(); // consume ]
            break;
        }

        const item = try readValueDepth(tokenizer, child_depth);
        items.append(tokenizer.allocator, item) catch {
            freeValue(tokenizer.allocator, item);
            return error.OutOfMemory;
        };

        const next_token = try tokenizer.peek();
        if (next_token.type == .comma) {
            _ = try tokenizer.next(); // consume comma
        } else if (next_token.type != .array_end) {
            return error.UnexpectedToken;
        }
    }

    const owned = items.toOwnedSlice(tokenizer.allocator) catch return error.OutOfMemory;
    return .{ .arr = owned };
}

fn readObject(tokenizer: *Tokenizer, depth: u16) TokenizerError!json.Value {
    if (depth >= tokenizer.opts.max_depth) return error.MaxDepthExceeded;
    const child_depth = depth + 1;

    var members: std.ArrayList(json.Member) = .empty;
    errdefer {
        for (members.items) |m| {
            tokenizer.allocator.free(m.k);
            freeValue(tokenizer.allocator, m.v);
        }
        members.deinit(tokenizer.allocator);
    }

    while (true) {
        const peek_token = try tokenizer.peek();
        if (peek_token.type == .object_end) {
            _ = try tokenizer.next(); // consume }
            break;
        }

        // Read key
        const key_token = try tokenizer.next();
        if (key_token.type != .string) return error.UnexpectedToken;

        // Dupe the key since tokenizer buffer will be reused
        const key = tokenizer.allocator.dupe(u8, key_token.bytes) catch return error.OutOfMemory;

        // Read colon
        const colon_token = tokenizer.next() catch |e| {
            tokenizer.allocator.free(key);
            return e;
        };
        if (colon_token.type != .colon) {
            tokenizer.allocator.free(key);
            return error.UnexpectedToken;
        }

        // Read value
        const value = readValueDepth(tokenizer, child_depth) catch |e| {
            tokenizer.allocator.free(key);
            return e;
        };

        members.append(tokenizer.allocator, .{ .k = key, .v = value }) catch {
            tokenizer.allocator.free(key);
            freeValue(tokenizer.allocator, value);
            return error.OutOfMemory;
        };

        const next_token = try tokenizer.peek();
        if (next_token.type == .comma) {
            _ = try tokenizer.next(); // consume comma
        } else if (next_token.type != .object_end) {
            return error.UnexpectedToken;
        }
    }

    const owned = members.toOwnedSlice(tokenizer.allocator) catch return error.OutOfMemory;
    return .{ .obj = owned };
}

// ============================================================================
// Tests
// ============================================================================

test "tokenize empty object" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "{}", .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.object_start, t1.type);

    const t2 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.object_end, t2.type);

    const t3 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.eof, t3.type);
}

test "tokenize empty array" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "[]", .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.array_start, t1.type);

    const t2 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.array_end, t2.type);
}

test "tokenize primitives" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "true false null", .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.true_literal, t1.type);

    const t2 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.false_literal, t2.type);

    const t3 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.null_literal, t3.type);
}

test "tokenize string" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "\"hello world\"", .{});
    defer tokenizer.deinit();

    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, t.type);
    try std.testing.expectEqualStrings("hello world", t.bytes);
}

test "tokenize string with escapes" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "\"hello\\nworld\\t!\"", .{});
    defer tokenizer.deinit();

    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, t.type);
    try std.testing.expectEqualStrings("hello\nworld\t!", t.bytes);
}

test "tokenize string with unicode escape" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "\"\\u0048\\u0065\\u006C\\u006C\\u006F\"", .{});
    defer tokenizer.deinit();

    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, t.type);
    try std.testing.expectEqualStrings("Hello", t.bytes);
}

test "tokenize numbers" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "42 -17 3.14 1e10 -2.5e-3", .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t1.type);
    try std.testing.expectEqualStrings("42", t1.bytes);

    const t2 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t2.type);
    try std.testing.expectEqualStrings("-17", t2.bytes);

    const t3 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t3.type);
    try std.testing.expectEqualStrings("3.14", t3.bytes);

    const t4 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t4.type);
    try std.testing.expectEqualStrings("1e10", t4.bytes);

    const t5 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t5.type);
    try std.testing.expectEqualStrings("-2.5e-3", t5.bytes);
}

test "tokenize object" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "{\"name\": \"Alice\", \"age\": 30}", .{});
    defer tokenizer.deinit();

    try std.testing.expectEqual(TokenType.object_start, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.string, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.colon, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.string, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.comma, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.string, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.colon, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.number, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.object_end, (try tokenizer.next()).type);
}

test "peek token" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "[1, 2]", .{});
    defer tokenizer.deinit();

    const peeked = try tokenizer.peek();
    try std.testing.expectEqual(TokenType.array_start, peeked.type);

    const next = try tokenizer.next();
    try std.testing.expectEqual(TokenType.array_start, next.type);
}

test "skip value - primitive" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "42 true", .{});
    defer tokenizer.deinit();

    try tokenizer.skipValue();
    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.true_literal, t.type);
}

test "skip value - object" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "{\"a\": {\"b\": 1}, \"c\": 2} true", .{});
    defer tokenizer.deinit();

    try tokenizer.skipValue();
    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.true_literal, t.type);
}

test "skip value - array" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "[[1, 2], [3, 4]] false", .{});
    defer tokenizer.deinit();

    try tokenizer.skipValue();
    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.false_literal, t.type);
}

test "line and column tracking" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "{\n  \"key\": 1\n}", .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next(); // {
    try std.testing.expectEqual(@as(u32, 1), t1.line);
    try std.testing.expectEqual(@as(u32, 1), t1.col);

    const t2 = try tokenizer.next(); // "key"
    try std.testing.expectEqual(@as(u32, 2), t2.line);
    try std.testing.expectEqual(@as(u32, 3), t2.col);
}

test "readValue primitive types" {
    // Test null
    {
        var tokenizer = Tokenizer.init(std.testing.allocator, "null", .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .null);
    }

    // Test booleans
    {
        var tokenizer = Tokenizer.init(std.testing.allocator, "true", .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .bool);
        try std.testing.expect(value.bool == true);
    }

    // Test string
    {
        var tokenizer = Tokenizer.init(std.testing.allocator, "\"hello\"", .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .str);
        try std.testing.expectEqualStrings("hello", value.str);
    }

    // Test number
    {
        var tokenizer = Tokenizer.init(std.testing.allocator, "42", .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqualStrings("42", value.num.lexeme);
    }
}

test "readValue array" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "[1, true, \"test\"]", .{});
    defer tokenizer.deinit();
    const value = try readValue(&tokenizer);
    defer freeValue(std.testing.allocator, value);

    try std.testing.expect(value == .arr);
    try std.testing.expectEqual(@as(usize, 3), value.arr.len);
    try std.testing.expect(value.arr[0] == .num);
    try std.testing.expect(value.arr[1] == .bool);
    try std.testing.expect(value.arr[2] == .str);
}

test "readValue object" {
    var tokenizer = Tokenizer.init(std.testing.allocator, "{\"name\": \"Alice\", \"age\": 30}", .{});
    defer tokenizer.deinit();
    const value = try readValue(&tokenizer);
    defer freeValue(std.testing.allocator, value);

    try std.testing.expect(value == .obj);
    try std.testing.expectEqual(@as(usize, 2), value.obj.len);
    try std.testing.expectEqualStrings("name", value.obj[0].k);
    try std.testing.expect(value.obj[0].v == .str);
    try std.testing.expectEqualStrings("Alice", value.obj[0].v.str);
}

// SEC-0002 / QUAL-0027 (streaming): unbounded native recursion in
// readValue->readArray->readValue must be capped by options.max_depth so a
// deeply nested "[[[[..." document returns an error instead of overflowing the
// native stack.
test "readValue enforces max_depth on deep nesting (SEC-0002)" {
    const depth: usize = 5000; // far beyond the default max_depth of 256
    const input = ("[" ** depth);
    var tokenizer = Tokenizer.init(std.testing.allocator, input, .{ .max_depth = 256 });
    defer tokenizer.deinit();
    try std.testing.expectError(error.MaxDepthExceeded, readValue(&tokenizer));
}

// SEC-0014 / GAP-0001: the streaming tokenizer must build Number.digits from the
// full mantissa (integer + fraction) with the correct exp10 so the resulting
// Number compares equal to the canonical strict parser's value.
test "readValue fractional numbers match canonical parser (SEC-0014/GAP-0001)" {
    const cases = [_][]const u8{ "3.14", "0.5", "123.456", "1e3", "2.5e-2", "-0.001", "42" };
    for (cases) |lexeme| {
        var err: json.ParseError = undefined;
        var doc = try json.parse(std.testing.allocator, lexeme, .{}, &err);
        defer doc.deinit();
        try std.testing.expect(doc.root == .num);
        const reference = doc.root.num;

        var tokenizer = Tokenizer.init(std.testing.allocator, lexeme, .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqual(@as(i32, 0), reference.compare(value.num));
    }
}

// QUAL-0012 / SEC-0004 (tokenizer twin): a number with an absurdly long exponent
// must not panic on i32 overflow; saturating arithmetic clamps the magnitude.
test "readValue absurd exponent does not panic (QUAL-0012/SEC-0004)" {
    inline for (.{ "1e9999999999", "1e-9999999999", "2.5e9999999999" }) |lexeme| {
        var tokenizer = Tokenizer.init(std.testing.allocator, lexeme, .{});
        defer tokenizer.deinit();
        const value = try readValue(&tokenizer);
        defer freeValue(std.testing.allocator, value);
        try std.testing.expect(value == .num);
    }
}

// ============================================================================
// Reader-based Streaming Tokenizer
// ============================================================================

/// Options for reader-based tokenizer
pub const ReaderTokenizerOptions = struct {
    /// Maximum nesting depth for skipValue
    max_depth: u16 = 256,
    /// Maximum string length to decode
    max_string_len: usize = 1024 * 1024,
    /// Buffer size for reading from the reader
    buffer_size: usize = 4096,
};

/// Reader tokenizer error codes
pub const ReaderTokenizerError = error{
    UnexpectedEof,
    UnexpectedToken,
    InvalidUtf8,
    InvalidString,
    InvalidEscape,
    InvalidSurrogate,
    InvalidNumber,
    /// Nesting depth exceeded `ReaderTokenizerOptions.max_depth` (SEC-0002).
    MaxDepthExceeded,
    OutOfMemory,
    IoError,
    BufferOverflow,
};

/// A streaming JSON tokenizer that reads from any std.Io.Reader
/// Enables parsing JSON from files, sockets, or any other stream
/// without loading the entire input into memory.
pub fn ReaderTokenizer(comptime ReaderType: type) type {
    return struct {
        const Self = @This();

        /// Internal buffer for reading from the reader
        read_buffer: []u8,
        /// Current position in the buffer
        buf_pos: usize,
        /// Amount of valid data in the buffer
        buf_len: usize,
        /// The underlying reader
        reader: ReaderType,
        /// Current line number. SEC-0024: `u64` so a >4 GiB single-line stream
        /// cannot overflow the counter on the per-byte `self.line += 1` /
        /// `self.col += 1` increments.
        line: u64,
        /// Current column number. SEC-0024: widened to `u64` (see `line`).
        col: u64,
        /// Total bytes read (for error reporting)
        total_read: usize,
        /// Options
        opts: ReaderTokenizerOptions,
        /// Allocator
        allocator: std.mem.Allocator,
        /// Buffer for strings
        string_buffer: std.ArrayList(u8),
        /// Buffer for number lexemes
        number_buffer: std.ArrayList(u8),
        /// Peeked token
        peeked: ?Token,
        /// End of stream reached
        eof_reached: bool,

        /// Initialize a new reader tokenizer
        pub fn init(allocator: std.mem.Allocator, reader: ReaderType, opts: ReaderTokenizerOptions) !Self {
            const buf = try allocator.alloc(u8, opts.buffer_size);
            return .{
                .read_buffer = buf,
                .buf_pos = 0,
                .buf_len = 0,
                .reader = reader,
                .line = 1,
                .col = 1,
                .total_read = 0,
                .opts = opts,
                .allocator = allocator,
                .string_buffer = .empty,
                .number_buffer = .empty,
                .peeked = null,
                .eof_reached = false,
            };
        }

        /// Clean up tokenizer resources
        pub fn deinit(self: *Self) void {
            self.allocator.free(self.read_buffer);
            self.string_buffer.deinit(self.allocator);
            self.number_buffer.deinit(self.allocator);
        }

        /// Get the next token
        pub fn next(self: *Self) ReaderTokenizerError!Token {
            // Return peeked token if available
            if (self.peeked) |token| {
                self.peeked = null;
                return token;
            }

            self.skipWhitespace();

            // QUAL-0014: only a genuine end-of-stream becomes an `.eof` token; a
            // real read error from the underlying reader must surface instead of
            // being masked as a clean EOF (which silently truncates the stream).
            const c = self.peekByte() catch |e| switch (e) {
                error.EndOfStream => return Token{
                    .type = .eof,
                    .bytes = "",
                    .line = self.line,
                    .col = self.col,
                    .offset = @intCast(self.total_read),
                },
                else => return error.IoError,
            };

            const start_line = self.line;
            const start_col = self.col;
            const start_pos = self.total_read;

            return switch (c) {
                '{' => {
                    self.advance();
                    return Token{ .type = .object_start, .bytes = "{", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                '}' => {
                    self.advance();
                    return Token{ .type = .object_end, .bytes = "}", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                '[' => {
                    self.advance();
                    return Token{ .type = .array_start, .bytes = "[", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                ']' => {
                    self.advance();
                    return Token{ .type = .array_end, .bytes = "]", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                ':' => {
                    self.advance();
                    return Token{ .type = .colon, .bytes = ":", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                ',' => {
                    self.advance();
                    return Token{ .type = .comma, .bytes = ",", .line = start_line, .col = start_col, .offset = @intCast(start_pos) };
                },
                '"' => self.scanString(start_line, start_col, start_pos),
                't' => self.scanTrue(start_line, start_col, start_pos),
                'f' => self.scanFalse(start_line, start_col, start_pos),
                'n' => self.scanNull(start_line, start_col, start_pos),
                '-', '0'...'9' => self.scanNumber(start_line, start_col, start_pos),
                else => error.UnexpectedToken,
            };
        }

        /// Peek at the next token without consuming it
        pub fn peek(self: *Self) ReaderTokenizerError!Token {
            if (self.peeked) |token| {
                return token;
            }
            self.peeked = try self.next();
            return self.peeked.?;
        }

        /// Skip the current value. SEC-0002: fully iterative with a `usize`
        /// nesting `depth` checked against `opts.max_depth`, so a deeply nested
        /// stream returns `error.MaxDepthExceeded` instead of overflowing the
        /// `u16` counter or the native stack. QUAL-0038: uses the same depth
        /// convention as `readArrayFromReader`/`readObjectFromReader` so the
        /// same `max_depth` accepts/rejects the same nesting on both paths.
        pub fn skipValue(self: *Self) ReaderTokenizerError!void {
            const token = try self.next();

            switch (token.type) {
                .object_start, .array_start => {
                    // QUAL-0038: `depth` counts containers already entered;
                    // reject before entering one more when `depth >= max_depth`.
                    var depth: usize = 0;
                    if (depth >= self.opts.max_depth) return error.MaxDepthExceeded;
                    depth += 1; // entered the outermost container
                    while (depth > 0) {
                        const t = try self.next();
                        switch (t.type) {
                            .object_start, .array_start => {
                                if (depth >= self.opts.max_depth) return error.MaxDepthExceeded;
                                depth += 1;
                            },
                            .object_end, .array_end => depth -= 1,
                            .eof => return error.UnexpectedEof,
                            else => {},
                        }
                    }
                },
                .string, .number, .true_literal, .false_literal, .null_literal => {},
                .eof => return error.UnexpectedEof,
                else => return error.UnexpectedToken,
            }
        }

        // ========================================================================
        // Internal functions
        // ========================================================================

        /// Ensure we have at least one byte in the buffer
        fn ensureBuffer(self: *Self) !void {
            if (self.buf_pos >= self.buf_len) {
                if (self.eof_reached) return error.EndOfStream;
                const n = self.reader.readSliceShort(self.read_buffer) catch return error.IoError;
                if (n == 0) {
                    self.eof_reached = true;
                    return error.EndOfStream;
                }
                self.buf_pos = 0;
                self.buf_len = n;
            }
        }

        /// Peek at the current byte without consuming it
        fn peekByte(self: *Self) !u8 {
            try self.ensureBuffer();
            return self.read_buffer[self.buf_pos];
        }

        /// Consume the current byte and advance
        fn advance(self: *Self) void {
            if (self.buf_pos < self.buf_len) {
                const c = self.read_buffer[self.buf_pos];
                if (c == '\n') {
                    self.line += 1;
                    self.col = 1;
                } else {
                    self.col += 1;
                }
                self.buf_pos += 1;
                self.total_read += 1;
            }
        }

        /// Read and consume the next byte
        fn readByte(self: *Self) !u8 {
            try self.ensureBuffer();
            const c = self.read_buffer[self.buf_pos];
            self.advance();
            return c;
        }

        fn skipWhitespace(self: *Self) void {
            while (true) {
                const c = self.peekByte() catch return;
                switch (c) {
                    ' ', '\t', '\r', '\n' => self.advance(),
                    else => return,
                }
            }
        }

        fn scanString(self: *Self, start_line: u64, start_col: u64, start_pos: usize) ReaderTokenizerError!Token {
            self.advance(); // consume opening quote
            self.string_buffer.clearRetainingCapacity();

            while (true) {
                const c = self.readByte() catch return error.UnexpectedEof;

                if (c == '"') {
                    return Token{
                        .type = .string,
                        .bytes = self.string_buffer.items,
                        .line = start_line,
                        .col = start_col,
                        .offset = @intCast(start_pos),
                    };
                }

                if (c == '\\') {
                    const escaped = self.readByte() catch return error.UnexpectedEof;
                    switch (escaped) {
                        '"' => self.string_buffer.append(self.allocator, '"') catch return error.OutOfMemory,
                        '\\' => self.string_buffer.append(self.allocator, '\\') catch return error.OutOfMemory,
                        '/' => self.string_buffer.append(self.allocator, '/') catch return error.OutOfMemory,
                        'b' => self.string_buffer.append(self.allocator, 0x08) catch return error.OutOfMemory,
                        'f' => self.string_buffer.append(self.allocator, 0x0C) catch return error.OutOfMemory,
                        'n' => self.string_buffer.append(self.allocator, '\n') catch return error.OutOfMemory,
                        'r' => self.string_buffer.append(self.allocator, '\r') catch return error.OutOfMemory,
                        't' => self.string_buffer.append(self.allocator, '\t') catch return error.OutOfMemory,
                        'u' => {
                            const cp = self.parseUnicodeEscape() catch return error.InvalidEscape;
                            self.appendCodepoint(cp) catch return error.OutOfMemory;
                        },
                        else => return error.InvalidEscape,
                    }
                } else if (c < 0x20) {
                    return error.InvalidString;
                } else if (c >= 0x80) {
                    // UTF-8 multi-byte - first byte already consumed.
                    // SEC-0013: assemble the full sequence and validate it
                    // (continuation bytes, overlong forms, surrogates) before
                    // appending, mirroring the in-memory tokenizer. Previously
                    // continuation bytes were copied verbatim with no checks.
                    const seq_len = unicode.utf8SeqLen(c) catch return error.InvalidUtf8;
                    var seq: [4]u8 = undefined;
                    seq[0] = c;
                    var i: usize = 1;
                    while (i < seq_len) : (i += 1) {
                        seq[i] = self.readByte() catch return error.UnexpectedEof;
                    }
                    if (!unicode.isValidUtf8Seq(seq[0..seq_len])) return error.InvalidUtf8;
                    self.string_buffer.appendSlice(self.allocator, seq[0..seq_len]) catch return error.OutOfMemory;
                } else {
                    self.string_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                }
            }
        }

        fn parseUnicodeEscape(self: *Self) !u21 {
            var hex: [4]u8 = undefined;
            var i: usize = 0;
            while (i < 4) : (i += 1) {
                hex[i] = self.readByte() catch return error.InvalidEscape;
            }

            const cp1 = std.fmt.parseInt(u16, &hex, 16) catch return error.InvalidEscape;

            // Check for surrogate pair
            if (cp1 >= 0xD800 and cp1 <= 0xDBFF) {
                const b1 = self.readByte() catch return error.InvalidSurrogate;
                const b2 = self.readByte() catch return error.InvalidSurrogate;
                if (b1 != '\\' or b2 != 'u') return error.InvalidSurrogate;

                var hex2: [4]u8 = undefined;
                i = 0;
                while (i < 4) : (i += 1) {
                    hex2[i] = self.readByte() catch return error.InvalidSurrogate;
                }

                const cp2 = std.fmt.parseInt(u16, &hex2, 16) catch return error.InvalidEscape;
                if (cp2 < 0xDC00 or cp2 > 0xDFFF) return error.InvalidSurrogate;

                const high: u21 = cp1 - 0xD800;
                const low: u21 = cp2 - 0xDC00;
                return 0x10000 + (high << 10) + low;
            }

            if (cp1 >= 0xDC00 and cp1 <= 0xDFFF) return error.InvalidSurrogate;

            return cp1;
        }

        fn appendCodepoint(self: *Self, cp: u21) !void {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf8;
            try self.string_buffer.appendSlice(self.allocator, buf[0..len]);
        }

        fn scanTrue(self: *Self, start_line: u64, start_col: u64, start_pos: usize) ReaderTokenizerError!Token {
            const expected = "true";
            var i: usize = 0;
            while (i < expected.len) : (i += 1) {
                const c = self.readByte() catch return error.UnexpectedEof;
                if (c != expected[i]) return error.UnexpectedToken;
            }
            return Token{
                .type = .true_literal,
                .bytes = "true",
                .line = start_line,
                .col = start_col,
                .offset = @intCast(start_pos),
            };
        }

        fn scanFalse(self: *Self, start_line: u64, start_col: u64, start_pos: usize) ReaderTokenizerError!Token {
            const expected = "false";
            var i: usize = 0;
            while (i < expected.len) : (i += 1) {
                const c = self.readByte() catch return error.UnexpectedEof;
                if (c != expected[i]) return error.UnexpectedToken;
            }
            return Token{
                .type = .false_literal,
                .bytes = "false",
                .line = start_line,
                .col = start_col,
                .offset = @intCast(start_pos),
            };
        }

        fn scanNull(self: *Self, start_line: u64, start_col: u64, start_pos: usize) ReaderTokenizerError!Token {
            const expected = "null";
            var i: usize = 0;
            while (i < expected.len) : (i += 1) {
                const c = self.readByte() catch return error.UnexpectedEof;
                if (c != expected[i]) return error.UnexpectedToken;
            }
            return Token{
                .type = .null_literal,
                .bytes = "null",
                .line = start_line,
                .col = start_col,
                .offset = @intCast(start_pos),
            };
        }

        fn scanNumber(self: *Self, start_line: u64, start_col: u64, start_pos: usize) ReaderTokenizerError!Token {
            self.number_buffer.clearRetainingCapacity();

            // First character already peeked
            var c = self.peekByte() catch return error.UnexpectedEof;

            // Optional minus sign
            if (c == '-') {
                self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                self.advance();
                c = self.peekByte() catch return error.UnexpectedEof;
            }

            // Integer part
            if (c == '0') {
                self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                self.advance();
            } else if (c >= '1' and c <= '9') {
                while (true) {
                    self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                    self.advance();
                    c = self.peekByte() catch break;
                    if (c < '0' or c > '9') break;
                }
            } else {
                return error.InvalidNumber;
            }

            // Optional fractional part
            c = self.peekByte() catch {
                return Token{
                    .type = .number,
                    .bytes = self.number_buffer.items,
                    .line = start_line,
                    .col = start_col,
                    .offset = @intCast(start_pos),
                };
            };

            if (c == '.') {
                self.number_buffer.append(self.allocator, '.') catch return error.OutOfMemory;
                self.advance();
                c = self.peekByte() catch return error.InvalidNumber;
                if (c < '0' or c > '9') return error.InvalidNumber;
                while (c >= '0' and c <= '9') {
                    self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                    self.advance();
                    c = self.peekByte() catch break;
                }
            }

            // Optional exponent part
            c = self.peekByte() catch {
                return Token{
                    .type = .number,
                    .bytes = self.number_buffer.items,
                    .line = start_line,
                    .col = start_col,
                    .offset = @intCast(start_pos),
                };
            };

            if (c == 'e' or c == 'E') {
                self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                self.advance();
                c = self.peekByte() catch return error.InvalidNumber;
                if (c == '+' or c == '-') {
                    self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                    self.advance();
                    c = self.peekByte() catch return error.InvalidNumber;
                }
                if (c < '0' or c > '9') return error.InvalidNumber;
                while (c >= '0' and c <= '9') {
                    self.number_buffer.append(self.allocator, c) catch return error.OutOfMemory;
                    self.advance();
                    c = self.peekByte() catch break;
                }
            }

            return Token{
                .type = .number,
                .bytes = self.number_buffer.items,
                .line = start_line,
                .col = start_col,
                .offset = @intCast(start_pos),
            };
        }
    };
}

/// Create a reader tokenizer from any reader type
pub fn readerTokenizer(allocator: std.mem.Allocator, reader: anytype, opts: ReaderTokenizerOptions) !ReaderTokenizer(@TypeOf(reader)) {
    return ReaderTokenizer(@TypeOf(reader)).init(allocator, reader, opts);
}

/// Read the next JSON value from a reader tokenizer
pub fn readValueFromReader(tokenizer: anytype) ReaderTokenizerError!json.Value {
    return readValueFromReaderDepth(tokenizer, 0);
}

/// Internal depth-tracking reader for the streaming reader path.
/// SEC-0002: enforce `options.max_depth` so a stream of '[' bytes returns an
/// error instead of overflowing the native stack.
fn readValueFromReaderDepth(tokenizer: anytype, depth: u16) ReaderTokenizerError!json.Value {
    const token = try tokenizer.next();

    return switch (token.type) {
        .null_literal => .null,
        .true_literal => .{ .bool = true },
        .false_literal => .{ .bool = false },
        .string => .{ .str = tokenizer.allocator.dupe(u8, token.bytes) catch return error.OutOfMemory },
        .number => .{ .num = parseNumberToken(tokenizer.allocator, token.bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidNumber,
        } },
        .array_start => try readArrayFromReader(tokenizer, depth),
        .object_start => try readObjectFromReader(tokenizer, depth),
        .eof => error.UnexpectedEof,
        else => error.UnexpectedToken,
    };
}

fn readArrayFromReader(tokenizer: anytype, depth: u16) ReaderTokenizerError!json.Value {
    if (depth >= tokenizer.opts.max_depth) return error.MaxDepthExceeded;
    const child_depth = depth + 1;

    var items: std.ArrayList(json.Value) = .empty;
    errdefer {
        for (items.items) |item| freeValue(tokenizer.allocator, item);
        items.deinit(tokenizer.allocator);
    }

    while (true) {
        const peek_token = try tokenizer.peek();
        if (peek_token.type == .array_end) {
            _ = try tokenizer.next();
            break;
        }

        const item = try readValueFromReaderDepth(tokenizer, child_depth);
        items.append(tokenizer.allocator, item) catch {
            freeValue(tokenizer.allocator, item);
            return error.OutOfMemory;
        };

        const next_token = try tokenizer.peek();
        if (next_token.type == .comma) {
            _ = try tokenizer.next();
        } else if (next_token.type != .array_end) {
            return error.UnexpectedToken;
        }
    }

    const owned = items.toOwnedSlice(tokenizer.allocator) catch return error.OutOfMemory;
    return .{ .arr = owned };
}

fn readObjectFromReader(tokenizer: anytype, depth: u16) ReaderTokenizerError!json.Value {
    if (depth >= tokenizer.opts.max_depth) return error.MaxDepthExceeded;
    const child_depth = depth + 1;

    var members: std.ArrayList(json.Member) = .empty;
    errdefer {
        for (members.items) |m| {
            tokenizer.allocator.free(m.k);
            freeValue(tokenizer.allocator, m.v);
        }
        members.deinit(tokenizer.allocator);
    }

    while (true) {
        const peek_token = try tokenizer.peek();
        if (peek_token.type == .object_end) {
            _ = try tokenizer.next();
            break;
        }

        const key_token = try tokenizer.next();
        if (key_token.type != .string) return error.UnexpectedToken;

        const key = tokenizer.allocator.dupe(u8, key_token.bytes) catch return error.OutOfMemory;

        const colon_token = tokenizer.next() catch |e| {
            tokenizer.allocator.free(key);
            return e;
        };
        if (colon_token.type != .colon) {
            tokenizer.allocator.free(key);
            return error.UnexpectedToken;
        }

        const value = readValueFromReaderDepth(tokenizer, child_depth) catch |e| {
            tokenizer.allocator.free(key);
            return e;
        };

        members.append(tokenizer.allocator, .{ .k = key, .v = value }) catch {
            tokenizer.allocator.free(key);
            freeValue(tokenizer.allocator, value);
            return error.OutOfMemory;
        };

        const next_token = try tokenizer.peek();
        if (next_token.type == .comma) {
            _ = try tokenizer.next();
        } else if (next_token.type != .object_end) {
            return error.UnexpectedToken;
        }
    }

    const owned = members.toOwnedSlice(tokenizer.allocator) catch return error.OutOfMemory;
    return .{ .obj = owned };
}

// ============================================================================
// Reader Tokenizer Tests
// ============================================================================

test "ReaderTokenizer basic object" {
    const allocator = std.testing.allocator;
    const input = "{\"name\": \"Alice\", \"age\": 30}";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    try std.testing.expectEqual(TokenType.object_start, (try tokenizer.next()).type);
    const key1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, key1.type);
    try std.testing.expectEqualStrings("name", key1.bytes);
    try std.testing.expectEqual(TokenType.colon, (try tokenizer.next()).type);
    const val1 = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, val1.type);
    try std.testing.expectEqualStrings("Alice", val1.bytes);
    try std.testing.expectEqual(TokenType.comma, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.string, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.colon, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.number, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.object_end, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.eof, (try tokenizer.next()).type);
}

test "ReaderTokenizer array" {
    const allocator = std.testing.allocator;
    const input = "[1, true, null, \"test\"]";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    try std.testing.expectEqual(TokenType.array_start, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.number, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.comma, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.true_literal, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.comma, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.null_literal, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.comma, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.string, (try tokenizer.next()).type);
    try std.testing.expectEqual(TokenType.array_end, (try tokenizer.next()).type);
}

test "ReaderTokenizer unicode escape" {
    const allocator = std.testing.allocator;
    const input = "\"Hello \\u0048\\u0065\\u006C\\u006C\\u006F\"";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    const token = try tokenizer.next();
    try std.testing.expectEqual(TokenType.string, token.type);
    try std.testing.expectEqualStrings("Hello Hello", token.bytes);
}

test "ReaderTokenizer read value" {
    const allocator = std.testing.allocator;
    const input = "{\"items\": [1, 2, 3], \"active\": true}";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    const value = try readValueFromReader(&tokenizer);
    defer freeValue(allocator, value);

    try std.testing.expect(value == .obj);
    try std.testing.expectEqual(@as(usize, 2), value.obj.len);
    try std.testing.expectEqualStrings("items", value.obj[0].k);
    try std.testing.expect(value.obj[0].v == .arr);
    try std.testing.expectEqual(@as(usize, 3), value.obj[0].v.arr.len);
}

test "ReaderTokenizer skip value" {
    const allocator = std.testing.allocator;
    const input = "{\"skip\": {\"nested\": [1,2,3]}} true";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    try tokenizer.skipValue();
    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.true_literal, t.type);
}

test "ReaderTokenizer number formats" {
    const allocator = std.testing.allocator;
    const input = "42 -17 3.14 1e10 -2.5e-3";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();

    const t1 = try tokenizer.next();
    try std.testing.expectEqualStrings("42", t1.bytes);

    const t2 = try tokenizer.next();
    try std.testing.expectEqualStrings("-17", t2.bytes);

    const t3 = try tokenizer.next();
    try std.testing.expectEqualStrings("3.14", t3.bytes);

    const t4 = try tokenizer.next();
    try std.testing.expectEqualStrings("1e10", t4.bytes);

    const t5 = try tokenizer.next();
    try std.testing.expectEqualStrings("-2.5e-3", t5.bytes);
}

// SEC-0002 (reader variant): readValueFromReader must enforce max_depth on a
// stream of '[' bytes instead of overflowing the native stack.
test "readValueFromReader enforces max_depth (SEC-0002)" {
    const allocator = std.testing.allocator;
    const input = ("[" ** 5000);
    var reader: std.Io.Reader = .fixed(input);
    var tokenizer = try readerTokenizer(allocator, &reader, .{ .max_depth = 256 });
    defer tokenizer.deinit();
    try std.testing.expectError(error.MaxDepthExceeded, readValueFromReader(&tokenizer));
}

// SEC-0013: the reader tokenizer must validate UTF-8 continuation bytes; a
// UTF-8-encoded surrogate (\xED\xA0\x80) inside a string must be rejected.
test "ReaderTokenizer rejects invalid UTF-8 in strings (SEC-0013)" {
    const allocator = std.testing.allocator;
    const input = "\"\xED\xA0\x80\""; // quoted UTF-8 surrogate sequence
    var reader: std.Io.Reader = .fixed(input);
    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();
    try std.testing.expectError(error.InvalidUtf8, tokenizer.next());
}

// SEC-0014 / GAP-0001 (reader variant): fractional numbers from the reader
// tokenizer must compare equal to the canonical parser.
test "readValueFromReader fractional numbers match canonical parser (SEC-0014/GAP-0001)" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{ "3.14", "0.5", "123.456", "2.5e-2" };
    for (cases) |lexeme| {
        var err: json.ParseError = undefined;
        var doc = try json.parse(allocator, lexeme, .{}, &err);
        defer doc.deinit();
        const reference = doc.root.num;

        var reader: std.Io.Reader = .fixed(lexeme);
        var tokenizer = try readerTokenizer(allocator, &reader, .{});
        defer tokenizer.deinit();
        const value = try readValueFromReader(&tokenizer);
        defer freeValue(allocator, value);
        try std.testing.expect(value == .num);
        try std.testing.expectEqual(@as(i32, 0), reference.compare(value.num));
    }
}

// QUAL-0012 / SEC-0004 (reader variant): absurd exponent must not panic.
test "readValueFromReader absurd exponent does not panic (QUAL-0012/SEC-0004)" {
    const allocator = std.testing.allocator;
    const input = "1e9999999999";
    var reader: std.Io.Reader = .fixed(input);
    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();
    const value = try readValueFromReader(&tokenizer);
    defer freeValue(allocator, value);
    try std.testing.expect(value == .num);
}

// QUAL-0014: a reader that returns a genuine I/O error mid-stream must surface
// that error rather than masquerading as a clean end-of-stream.
const FailingReader = struct {
    bytes: []const u8,
    pos: usize = 0,
    fail_after: usize,

    fn readSliceShort(self: *FailingReader, buffer: []u8) !usize {
        if (self.pos >= self.fail_after) return error.ReadFailed;
        const remaining = self.bytes[self.pos..];
        const n = @min(buffer.len, remaining.len);
        @memcpy(buffer[0..n], remaining[0..n]);
        self.pos += n;
        return n;
    }
};

test "ReaderTokenizer surfaces IoError instead of EOF (QUAL-0014)" {
    const allocator = std.testing.allocator;
    // First read delivers "[1," then any subsequent read fails. The tokenizer
    // must not report a clean EOF token for the truncated stream.
    var failing = FailingReader{ .bytes = "[1,", .fail_after = 3 };
    var tokenizer = try readerTokenizer(allocator, &failing, .{});
    defer tokenizer.deinit();
    try std.testing.expectError(error.IoError, readValueFromReader(&tokenizer));
}

// SEC-0022: the reader-path number `lexeme` must be owned, not a borrowed slice
// into the reused/freed `number_buffer`. Reading a multi-element array of numbers
// previously left `arr[0].num.lexeme` aliasing the buffer, which the next number
// scan `clearRetainingCapacity()`'d and overwrote (corruption) and `deinit`
// freed (use-after-free). After the read completes, each element's `lexeme` must
// still hold its own bytes, and freeing under `std.testing.allocator` must be
// leak/double-free-clean.
test "readValueFromReader owns each number lexeme (SEC-0022)" {
    const allocator = std.testing.allocator;
    const input = "[1.5,2.5,3.5]";
    var reader: std.Io.Reader = .fixed(input);

    // A tiny buffer guarantees the number buffer is reused across the three
    // numbers (the bug's trigger), but even with the default buffer the
    // `clearRetainingCapacity()` on each scan is enough to corrupt an aliased
    // lexeme.
    var tokenizer = try readerTokenizer(allocator, &reader, .{ .buffer_size = 4 });
    defer tokenizer.deinit();

    const value = try readValueFromReader(&tokenizer);
    defer freeValue(allocator, value);

    try std.testing.expect(value == .arr);
    try std.testing.expectEqual(@as(usize, 3), value.arr.len);

    // Each element's lexeme must still be its own bytes after all three numbers
    // were decoded (the second/third scan must not have clobbered the first).
    try std.testing.expect(value.arr[0] == .num);
    try std.testing.expectEqualStrings("1.5", value.arr[0].num.lexeme);
    try std.testing.expectEqualStrings("2.5", value.arr[1].num.lexeme);
    try std.testing.expectEqualStrings("3.5", value.arr[2].num.lexeme);

    // The lexeme must not alias the tokenizer's number buffer (which is freed on
    // deinit) — proving the value outlives the reader.
    const buf_ptr = @intFromPtr(tokenizer.number_buffer.items.ptr);
    const buf_end = buf_ptr + tokenizer.number_buffer.capacity;
    const lex_ptr = @intFromPtr(value.arr[0].num.lexeme.ptr);
    try std.testing.expect(lex_ptr < buf_ptr or lex_ptr >= buf_end);
}

// SEC-0022 (UAF on serialize): the canonical exploit — read a value from a
// reader, deinit the tokenizer (freeing number_buffer), then read each lexeme.
// With the borrowed alias this read freed memory; with the fix the bytes are
// owned by the value and survive the tokenizer's destruction.
test "readValueFromReader number lexeme survives tokenizer deinit (SEC-0022)" {
    const allocator = std.testing.allocator;
    const input = "[1.5,2.5,3.5]";
    var reader: std.Io.Reader = .fixed(input);

    var tokenizer = try readerTokenizer(allocator, &reader, .{ .buffer_size = 4 });
    const value = try readValueFromReader(&tokenizer);
    defer freeValue(allocator, value);

    // Destroy the tokenizer (frees number_buffer) BEFORE inspecting lexemes.
    tokenizer.deinit();

    try std.testing.expect(value == .arr);
    try std.testing.expectEqualStrings("1.5", value.arr[0].num.lexeme);
    try std.testing.expectEqualStrings("2.5", value.arr[1].num.lexeme);
    try std.testing.expectEqualStrings("3.5", value.arr[2].num.lexeme);
}

// SEC-0024: the reader stream offset/line/col must not panic past 4 GiB. The
// `Token.offset` and reader `line`/`col` counters must be wide enough (or
// saturate) so a `total_read` beyond `maxInt(u32)` produces a defined token
// instead of a checked-illegal-cast / overflow panic.
test "Token offset/line/col are wide enough for >4GiB streams (SEC-0024)" {
    // Type-level guarantee: the token offset field must hold a value larger than
    // maxInt(u32) without truncation/panic. Constructing such a token must work.
    const big: u64 = @as(u64, std.math.maxInt(u32)) + 100;
    const tok = Token{
        .type = .eof,
        .bytes = "",
        .line = std.math.maxInt(u32) + @as(u64, 5),
        .col = std.math.maxInt(u32) + @as(u64, 7),
        .offset = big,
    };
    try std.testing.expectEqual(big, tok.offset);
    try std.testing.expect(tok.offset > std.math.maxInt(u32));
    try std.testing.expect(tok.line > std.math.maxInt(u32));
    try std.testing.expect(tok.col > std.math.maxInt(u32));

    // Reproduce the offset-cast overflow path: a reader whose total_read is
    // already past 4 GiB must emit its next token's offset without panicking.
    const allocator = std.testing.allocator;
    const input = "42";
    var reader: std.Io.Reader = .fixed(input);
    var tokenizer = try readerTokenizer(allocator, &reader, .{});
    defer tokenizer.deinit();
    tokenizer.total_read = @as(u64, std.math.maxInt(u32)) + 1; // simulate >4GiB consumed
    tokenizer.line = std.math.maxInt(u32); // near the line ceiling
    tokenizer.col = std.math.maxInt(u32); // near the col ceiling
    const t = try tokenizer.next();
    try std.testing.expectEqual(TokenType.number, t.type);
    try std.testing.expect(t.offset > std.math.maxInt(u32));
}

// QUAL-0038: skipValue and readValue must accept/reject the SAME nesting depth
// for a given max_depth. Build a document nested exactly at the limit and one
// level deeper, and assert both entry points agree on the accept/reject verdict.
test "skipValue and readValue agree on the depth boundary (QUAL-0038)" {
    const allocator = std.testing.allocator;
    const max_depth: u16 = 8;

    // A document with `n` nested arrays: "[[[...]]]" with n '[' and n ']'.
    const buildNested = struct {
        fn make(a: std.mem.Allocator, n: usize) ![]u8 {
            const buf = try a.alloc(u8, n * 2);
            for (0..n) |i| {
                buf[i] = '[';
                buf[buf.len - 1 - i] = ']';
            }
            return buf;
        }
    }.make;

    // Probe a range of nesting depths around the limit and require identical
    // accept/reject decisions from readValue and skipValue.
    var depth: usize = 1;
    while (depth <= max_depth + 3) : (depth += 1) {
        const doc = try buildNested(allocator, depth);
        defer allocator.free(doc);

        // readValue verdict.
        var read_ok = true;
        {
            var tok = Tokenizer.init(allocator, doc, .{ .max_depth = max_depth });
            defer tok.deinit();
            if (readValue(&tok)) |v| {
                freeValue(allocator, v);
            } else |err| {
                if (err == error.MaxDepthExceeded) read_ok = false else return err;
            }
        }

        // skipValue verdict.
        var skip_ok = true;
        {
            var tok = Tokenizer.init(allocator, doc, .{ .max_depth = max_depth });
            defer tok.deinit();
            if (tok.skipValue()) |_| {} else |err| {
                if (err == error.MaxDepthExceeded) skip_ok = false else return err;
            }
        }

        try std.testing.expectEqual(read_ok, skip_ok);
    }
}
