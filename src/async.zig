// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Async JSON Parsing Support
//!
//! Provides non-blocking JSON parsing capabilities for async contexts.
//! Supports incremental parsing that can yield and resume, enabling
//! integration with async I/O and event loops.
//!
//! Features:
//! - Incremental tokenization with suspend/resume
//! - Async-friendly value construction
//! - Progress callbacks for long-running parses
//! - Cancelation support

const std = @import("std");
const json = @import("json.zig");
const number_mod = @import("number.zig");

/// Async parser state
pub const AsyncState = enum {
    /// Ready to start or continue parsing
    ready,
    /// Parsing in progress
    parsing,
    /// Waiting for more input data
    waiting_for_data,
    /// Parse completed successfully
    completed,
    /// Parse failed with error
    failed,
    /// Parse was canceled
    canceled,
};

/// Progress information for async parsing
pub const ParseProgress = struct {
    /// Bytes processed so far
    bytes_processed: usize,
    /// Total bytes (if known)
    total_bytes: ?usize,
    /// Current nesting depth
    depth: u16,
    /// Number of values parsed
    values_parsed: usize,
    /// Estimated progress (0.0 to 1.0, if total_bytes known)
    progress: ?f32,
};

/// Async parse result
pub const AsyncParseResult = union(enum) {
    /// Parsing yielded, call resume to continue
    yielded: ParseProgress,
    /// Parsing completed successfully
    completed: json.Value,
    /// Need more input data
    need_data: usize,
    /// Error occurred
    err: ParseError,
};

/// Parse error with context
pub const ParseError = struct {
    code: ErrorCode,
    line: u32,
    col: u32,
    offset: usize,
    message: []const u8,

    pub const ErrorCode = enum {
        unexpected_eof,
        unexpected_token,
        invalid_utf8,
        invalid_string,
        invalid_escape,
        invalid_number,
        depth_exceeded,
        canceled,
        out_of_memory,
    };
};

/// Error recovery mode for async parsing
pub const ErrorRecoveryMode = enum {
    /// Stop parsing on first error (default)
    none,
    /// Skip invalid values and continue parsing next sibling
    skip_value,
    /// Try to resync at the next structural character
    resync,
};

/// Async parser options
pub const AsyncParseOptions = struct {
    /// Maximum nesting depth
    max_depth: u16 = 256,
    /// Maximum number of buffered bytes, as in `json.ParseOptions`
    max_bytes: usize = 8 * 1024 * 1024,
    /// Maximum number of values, as in `json.ParseOptions`
    max_nodes: u32 = 1_000_000,
    /// Yield every N bytes processed
    yield_interval: usize = 4096,
    /// Maximum decoded string length (enforced by the string scanner; a string
    /// whose decoded length would exceed this fails with `invalid_string`).
    max_string_len: usize = 1024 * 1024,
    // NOTE: a `json5` option was removed here. The async parser does not
    // implement JSON5 (comments, single-quoted/unquoted keys, hex/leading-dot
    // numbers, Infinity/NaN), and the field was never read -- advertising it
    // would silently do nothing. Use the synchronous `json.parse` with
    // `ParseOptions.json5 = true` for JSON5 input.
    /// Total input size (for progress reporting)
    total_size: ?usize = null,
    /// Error recovery mode
    recovery_mode: ErrorRecoveryMode = .none,
};

/// Incremental async JSON parser.
///
/// The input is buffered while `parse` looks for the end of the document, and
/// yields. The document is then parsed by `json.parse`, so that both parsers
/// accept the same documents.
pub const AsyncParser = struct {
    const Self = @This();

    /// Current state
    state: AsyncState,
    /// Allocator for value construction
    allocator: std.mem.Allocator,
    /// Parser options
    opts: AsyncParseOptions,
    /// Input buffer
    input: std.ArrayList(u8),
    /// Current parse position
    pos: usize,
    /// Line number
    line: u32,
    /// Column number
    col: u32,
    /// Current nesting depth
    depth: u16,
    /// Bytes processed since last yield
    bytes_since_yield: usize,
    /// Total bytes processed
    total_bytes_processed: usize,
    /// Values parsed
    values_parsed: usize,
    /// Cancel flag
    canceled: bool,
    /// Last error (if any)
    last_error: ?ParseError,
    /// Number of errors recovered during parsing
    errors_recovered: usize,
    /// List of recovered errors (when recovery mode is enabled)
    recovered_errors: std.ArrayList(ParseError),
    /// Bytes of the document parsed again after recovered errors
    bytes_reparsed: usize,
    /// Whether the last error can be one of the input, rather than a limit
    recoverable: bool = true,
    /// Whether `endInput` was called
    ended: bool,
    /// What `parse` found at `pos` while it looked for the end of the document
    scan: Scan,

    /// What recovered errors may cost: this many bytes parsed again, or this
    /// many times the document if that is more.
    const max_reparsed_bytes = 16 * 1024 * 1024;
    const max_reparses = 64;

    /// Where the search for the end of a document stands.
    const Scan = enum { start, between, scalar, string, escape, done, recovered };

    /// Initialize a new async parser
    pub fn init(allocator: std.mem.Allocator, opts: AsyncParseOptions) Self {
        return .{
            .state = .ready,
            .allocator = allocator,
            .opts = opts,
            .input = .empty,
            .pos = 0,
            .line = 1,
            .col = 1,
            .depth = 0,
            .bytes_since_yield = 0,
            .total_bytes_processed = 0,
            .values_parsed = 0,
            .canceled = false,
            .last_error = null,
            .errors_recovered = 0,
            .recovered_errors = .empty,
            .bytes_reparsed = 0,
            .ended = false,
            .scan = .start,
        };
    }

    /// Clean up parser resources
    pub fn deinit(self: *Self) void {
        self.input.deinit(self.allocator);
        self.recovered_errors.deinit(self.allocator);
    }

    /// Add input data to the parser
    pub fn addInput(self: *Self, data: []const u8) !void {
        // One byte too many is enough for `parse` to report the limit.
        const room = self.opts.max_bytes +| 1 -| self.input.items.len;
        try self.input.appendSlice(self.allocator, data[0..@min(data.len, room)]);
        self.ended = false;
        if (self.state == .waiting_for_data) {
            self.state = .ready;
        }
    }

    /// Signal end of input
    pub fn endInput(self: *Self) void {
        self.ended = true;
        if (self.state == .waiting_for_data) {
            self.state = .ready;
        }
    }

    /// Cancel the parse operation
    pub fn cancel(self: *Self) void {
        self.canceled = true;
        self.state = .canceled;
    }

    /// Reset the parser for reuse
    pub fn reset(self: *Self) void {
        self.input.clearRetainingCapacity();
        self.restart();
        self.bytes_since_yield = 0;
        self.total_bytes_processed = 0;
        self.values_parsed = 0;
        self.canceled = false;
        self.last_error = null;
        self.errors_recovered = 0;
        self.recovered_errors.clearRetainingCapacity();
        self.bytes_reparsed = 0;
        self.recoverable = true;
        self.ended = false;
        self.state = .ready;
    }

    /// Go to the start of the input buffer.
    fn restart(self: *Self) void {
        self.pos = 0;
        self.line = 1;
        self.col = 1;
        self.depth = 0;
        self.scan = .start;
    }

    /// Parse incrementally, yielding periodically
    pub fn parse(self: *Self) AsyncParseResult {
        if (self.canceled) {
            return .{ .err = .{
                .code = .canceled,
                .line = self.line,
                .col = self.col,
                .offset = self.pos,
                .message = "Parse canceled",
            } };
        }

        if (self.state == .failed) {
            return .{ .err = self.last_error.? };
        }

        self.state = .parsing;
        if (self.scan == .recovered) {
            self.seek(0);
            self.restart();
        }

        while (self.scan != .done and self.pos < self.input.items.len) {
            if (self.bytes_since_yield >= @max(1, self.opts.yield_interval)) {
                self.bytes_since_yield = 0;
                self.state = .ready;
                return .{ .yielded = self.getProgress() };
            }
            self.scanByte();
        }
        if (self.scan != .done and !self.ended and self.input.items.len <= self.opts.max_bytes) {
            self.state = .waiting_for_data;
            return .{ .need_data = 1 };
        }
        return self.parseDocument();
    }

    /// Get current progress
    pub fn getProgress(self: *Self) ParseProgress {
        const progress: ?f32 = if (self.opts.total_size) |total|
            @as(f32, @floatFromInt(self.total_bytes_processed)) / @as(f32, @floatFromInt(total))
        else
            null;

        return .{
            .bytes_processed = self.total_bytes_processed,
            .total_bytes = self.opts.total_size,
            .depth = self.depth,
            .values_parsed = self.values_parsed,
            .progress = progress,
        };
    }

    /// Get the list of errors that were recovered during parsing
    pub fn getRecoveredErrors(self: *Self) []const ParseError {
        return self.recovered_errors.items;
    }

    /// Skip to the next valid JSON value start position
    /// Used for error recovery - skips past invalid content to find next value
    pub fn skipToNextValue(self: *Self) void {
        var brace_depth: i32 = 0;
        var bracket_depth: i32 = 0;
        var in_string = false;
        var escape_next = false;

        while (self.pos < self.input.items.len) {
            const c = self.input.items[self.pos];

            if (escape_next) {
                escape_next = false;
                self.advance();
                continue;
            }

            if (in_string) {
                if (c == '\\') {
                    escape_next = true;
                } else if (c == '"') {
                    in_string = false;
                }
                self.advance();
                continue;
            }

            switch (c) {
                '"' => in_string = true,
                '{' => brace_depth += 1,
                '}' => {
                    brace_depth -= 1;
                    if (brace_depth < 0 and bracket_depth == 0) {
                        // Found closing brace of parent - stop here
                        return;
                    }
                },
                '[' => bracket_depth += 1,
                ']' => {
                    bracket_depth -= 1;
                    if (bracket_depth < 0 and brace_depth == 0) {
                        // Found closing bracket of parent - stop here
                        return;
                    }
                },
                ',' => {
                    if (brace_depth == 0 and bracket_depth == 0) {
                        // Found comma at our level - skip it and we're at next value
                        self.advance();
                        self.skipWhitespace();
                        return;
                    }
                },
                else => {},
            }

            self.advance();
        }
    }

    /// An array item or an object member
    const Item = struct { start: usize, container: u8 };

    /// The array item or the object member around `pos`. Null if there is none.
    /// The input before `pos` was parsed without an error.
    fn itemAround(self: *Self) error{OutOfMemory}!?Item {
        var starts: std.ArrayList(Item) = .empty;
        defer starts.deinit(self.allocator);
        var in_string = false;
        var escaped = false;
        for (self.input.items[0..self.pos], 1..) |c, next| {
            if (escaped) {
                escaped = false;
            } else if (in_string) {
                if (c == '\\') escaped = true;
                if (c == '"') in_string = false;
            } else switch (c) {
                '"' => in_string = true,
                '[', '{' => try starts.append(self.allocator, .{ .start = next, .container = c }),
                ']', '}' => _ = starts.pop(),
                ',' => if (starts.items.len > 0) {
                    starts.items[starts.items.len - 1].start = next;
                },
                else => {},
            }
        }
        return starts.getLastOrNull();
    }

    /// Try to recover from a parse error and continue parsing
    /// Returns true if recovery was successful and parsing can continue
    ///
    /// Removes the array item or the object member with the error, name and
    /// value, so that no value gets the name of another. A document above a limit
    /// is not cut down to it.
    ///
    /// The document is parsed again after each error, so that the number of
    /// errors is limited: to 64 in a document of 256 KiB or more, and to more in
    /// a smaller one.
    pub fn tryRecover(self: *Self, err: ParseError) bool {
        if (self.opts.recovery_mode == .none or !self.recoverable) {
            return false;
        }

        // In total, this keeps the time linear in the size of the document.
        const reparsed = self.bytes_reparsed +| self.input.items.len;
        if (reparsed > @max(max_reparsed_bytes, max_reparses *| self.input.items.len)) return false;
        self.bytes_reparsed = reparsed;
        const item = (self.itemAround() catch null) orelse return false;
        const start = item.start;
        // An error that cannot be recorded is not recovered.
        self.recovered_errors.ensureUnusedCapacity(self.allocator, 1) catch return false;

        // Skip to the next value
        self.seek(start);
        self.skipToNextValue();
        self.skipWhitespace();

        // Check if we're at a valid recovery point
        if (self.pos >= self.input.items.len) {
            return false;
        }

        const c = self.input.items[self.pos];
        // The end of another container does not go away with the item.
        if (c == '}' and item.container != '{' or c == ']' and item.container != '[') return false;

        // Check for end of container or start of new value
        if (c == '}' or c == ']' or c == ',' or c == '"' or
            c == '{' or c == '[' or c == 't' or c == 'f' or
            c == 'n' or c == '-' or (c >= '0' and c <= '9'))
        {
            // We're at a recovery point - remove what was skipped, and the
            // comma before it if nothing follows. The document is then parsed
            // again.
            var removed = false;
            for (self.input.items[start..self.pos]) |*skipped| {
                removed = removed or skipped.* != ' ';
                skipped.* = ' ';
            }
            if (c == '}' or c == ']') {
                const before = std.mem.trimEnd(u8, self.input.items[0..start], " \t\r\n");
                if (std.mem.endsWith(u8, before, ",")) {
                    self.input.items[before.len - 1] = ' ';
                    removed = true;
                }
            }
            if (!removed) return false;
            self.recovered_errors.appendAssumeCapacity(err);
            self.errors_recovered += 1;
            self.scan = .recovered;
            self.state = .parsing;
            self.last_error = null;
            return true;
        }

        return false;
    }

    // =========================================================================
    // Internal parsing functions
    // =========================================================================

    /// Look at one byte. `scan` is `.done` when no more input can turn the
    /// document into another one, or an invalid document into a valid one.
    fn scanByte(self: *Self) void {
        const c = self.input.items[self.pos];
        switch (self.scan) {
            .done, .recovered => return,
            .escape => self.scan = .string,
            .string => switch (c) {
                '\\' => self.scan = .escape,
                '"' => self.endOfValue(),
                else => {},
            },
            .start, .between, .scalar => switch (c) {
                ' ', '\t', '\r', '\n' => if (self.scan == .scalar) self.endOfValue(),
                '"' => {
                    self.values_parsed += 1;
                    self.scan = .string;
                },
                '[', '{' => {
                    self.values_parsed += 1;
                    if (self.depth > self.opts.max_depth or self.depth == std.math.maxInt(u16)) {
                        self.scan = .done;
                    } else {
                        self.depth += 1;
                        self.scan = .between;
                    }
                },
                ']', '}' => {
                    self.depth -|= 1;
                    self.endOfValue();
                },
                ',' => self.endOfValue(),
                ':' => {
                    // The string before it was a key.
                    self.values_parsed -|= 1;
                    self.endOfValue();
                },
                else => {
                    if (self.scan != .scalar) self.values_parsed += 1;
                    self.scan = .scalar;
                    // A byte order mark is not a value.
                    if (self.pos < 3 and std.mem.startsWith(u8, "\xEF\xBB\xBF", self.input.items[0 .. self.pos + 1])) {
                        self.values_parsed -= 1;
                        self.scan = .start;
                    }
                },
            },
        }
        self.advance();
        if (self.scan == .scalar and self.depth == 0) {
            for ([_][]const u8{ "null", "true", "false" }) |word| {
                const before = std.mem.cutSuffix(u8, self.input.items[0..self.pos], word) orelse continue;
                if (before.len == 0 or std.mem.findScalar(u8, "\xBF \t\r\n", before[before.len - 1]) != null) self.scan = .done;
            }
        }
    }

    fn endOfValue(self: *Self) void {
        self.scan = if (self.depth == 0) .done else .between;
    }

    /// Parse the buffered document.
    fn parseDocument(self: *Self) AsyncParseResult {
        var err = json.ParseError.init();
        var doc = json.parse(self.allocator, self.input.items, .{
            .max_bytes = self.opts.max_bytes,
            .max_depth = self.opts.max_depth,
            .max_nodes = self.opts.max_nodes,
        }, &err) catch |e| {
            self.recoverable = e == error.JsonParse;
            if (e == error.OutOfMemory) return self.fail(.out_of_memory, "OutOfMemory");
            self.seek(@min(err.offset, self.input.items.len));
            self.line = err.line;
            self.col = err.col;
            return self.fail(switch (err.code) {
                .UnexpectedEof => .unexpected_eof,
                .InvalidUtf8 => .invalid_utf8,
                .InvalidString => .invalid_string,
                .InvalidEscape, .InvalidSurrogate => .invalid_escape,
                .InvalidNumber => .invalid_number,
                .DepthLimit => .depth_exceeded,
                else => .unexpected_token,
            }, @tagName(err.code));
        };
        defer doc.deinit();

        const value = cloneValue(self.allocator, doc.root, self.opts.max_string_len) catch |e| {
            self.recoverable = false;
            return switch (e) {
                error.OutOfMemory => self.fail(.out_of_memory, "OutOfMemory"),
                error.StringTooLong => self.fail(.invalid_string, "StringTooLong"),
            };
        };
        self.seek(self.input.items.len);
        // What is added from here on is another document.
        self.input.clearRetainingCapacity();
        self.restart();
        self.bytes_reparsed = 0;
        self.state = .completed;
        return .{ .completed = value };
    }

    fn fail(self: *Self, code: ParseError.ErrorCode, message: []const u8) AsyncParseResult {
        self.state = .failed;
        self.last_error = .{
            .code = code,
            .line = self.line,
            .col = self.col,
            .offset = self.pos,
            .message = message,
        };
        return .{ .err = self.last_error.? };
    }

    /// Set the position without looking at the bytes on the way.
    fn seek(self: *Self, pos: usize) void {
        self.total_bytes_processed = self.total_bytes_processed -| self.pos + pos;
        self.pos = pos;
    }

    fn skipWhitespace(self: *Self) void {
        while (self.pos < self.input.items.len) {
            const c = self.input.items[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.advance();
            } else {
                break;
            }
        }
    }

    fn advance(self: *Self) void {
        if (self.pos < self.input.items.len) {
            if (self.input.items[self.pos] == '\n') {
                self.line +|= 1;
                self.col = 1;
            } else {
                self.col +|= 1;
            }
            self.pos += 1;
            self.bytes_since_yield += 1;
            self.total_bytes_processed += 1;
        }
    }
};

/// Copy a value of the main parser, which is freed with its document, into
/// memory for `freeValue`.
fn cloneValue(a: std.mem.Allocator, value: json.Value, max_string_len: usize) error{ OutOfMemory, StringTooLong }!json.Value {
    switch (value) {
        .null, .bool => return value,
        .num => |n| {
            const lexeme = try a.dupe(u8, n.lexeme);
            errdefer a.free(lexeme);
            return .{ .num = .{ .lexeme = lexeme, .sign = n.sign, .digits = try a.dupe(u8, n.digits), .exp10 = n.exp10 } };
        },
        .str => |s| {
            if (s.len > max_string_len) return error.StringTooLong;
            return .{ .str = try a.dupe(u8, s) };
        },
        .arr => |items| {
            var copy = try std.ArrayList(json.Value).initCapacity(a, items.len);
            errdefer {
                for (copy.items) |item| freeValue(a, item);
                copy.deinit(a);
            }
            for (items) |item| copy.appendAssumeCapacity(try cloneValue(a, item, max_string_len));
            return .{ .arr = try copy.toOwnedSlice(a) };
        },
        .obj => |members| {
            var copy = try std.ArrayList(json.Member).initCapacity(a, members.len);
            errdefer {
                for (copy.items) |m| {
                    a.free(m.k);
                    freeValue(a, m.v);
                }
                copy.deinit(a);
            }
            for (members) |m| {
                if (m.k.len > max_string_len) return error.StringTooLong;
                const key = try a.dupe(u8, m.k);
                errdefer a.free(key);
                copy.appendAssumeCapacity(.{ .k = key, .v = try cloneValue(a, m.v, max_string_len) });
            }
            return .{ .obj = try copy.toOwnedSlice(a) };
        },
    }
}

/// Free a JSON value and all its children
///
/// Note: unlike the public `json.freeValue`, async-produced `.num` values own
/// two heap allocations (`lexeme` and the normalized `digits`, both built in
/// `AsyncParser.parseNumber` so they outlive the parser's input buffer), so this
/// module's free path releases them. This is the correct freer for values
/// returned by `parseAsync`.
pub fn freeValue(allocator: std.mem.Allocator, value: json.Value) void {
    switch (value) {
        .null, .bool => {},
        .num => |n| {
            allocator.free(n.digits);
            allocator.free(n.lexeme);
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

// =============================================================================
// Async Iterator Interface
// =============================================================================

/// Async JSON value iterator.
///
/// Yields one value at a time from a parsed top-level value:
///   * array  -> yields each element in order;
///   * object -> yields each member's value in order;
///   * scalar -> yields that single value once.
///
/// Usage: feed the complete input via `addInput`, then call `next` until it
/// returns `null`. An error of the input is `error.ParseFailed`, with details in
/// `parser.last_error`. The first `next` call drives the underlying parser to
/// completion and caches the parsed root; subsequent calls walk the cached root.
///
/// Ownership: yielded values are BORROWED from the iterator's cached root. The
/// iterator owns all parsed storage and frees it in `deinit`; callers must not
/// free yielded values and must not use them after `deinit`.
pub const AsyncIterator = struct {
    const Self = @This();

    parser: AsyncParser,
    in_container: bool,
    container_type: ?ContainerType,
    items_yielded: usize,
    /// Cached parsed root (populated lazily on the first `next` call).
    root: ?json.Value,
    /// Whether parsing has been attempted (so we don't reparse after a failure
    /// or after consuming the single scalar value).
    parsed: bool,

    const ContainerType = enum { array, object };

    pub fn init(allocator: std.mem.Allocator, opts: AsyncParseOptions) Self {
        return .{
            .parser = AsyncParser.init(allocator, opts),
            .in_container = false,
            .container_type = null,
            .items_yielded = 0,
            .root = null,
            .parsed = false,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.root) |r| {
            freeValue(self.parser.allocator, r);
            self.root = null;
        }
        self.parser.deinit();
    }

    pub fn addInput(self: *Self, data: []const u8) !void {
        try self.parser.addInput(data);
    }

    /// Drive the parser to completion once and cache the root value.
    fn ensureParsed(self: *Self) error{ParseFailed}!json.Value {
        if (self.parsed) return self.root orelse error.ParseFailed;
        self.parsed = true;

        self.parser.endInput();

        var result = self.parser.parse();
        // Run the incremental state machine to completion. After `endInput`, it
        // needs no more data.
        while (true) {
            switch (result) {
                .completed => |v| {
                    self.root = v;
                    if (v == .arr) {
                        self.in_container = true;
                        self.container_type = .array;
                    } else if (v == .obj) {
                        self.in_container = true;
                        self.container_type = .object;
                    }
                    return v;
                },
                .yielded => result = self.parser.parse(),
                .need_data, .err => return error.ParseFailed,
            }
        }
    }

    /// Get the next value from the stream, or `null` when exhausted.
    pub fn next(self: *Self) error{ParseFailed}!?json.Value {
        const root = try self.ensureParsed();

        switch (root) {
            .arr => |arr| {
                if (self.items_yielded >= arr.len) return null;
                const v = arr[self.items_yielded];
                self.items_yielded += 1;
                return v;
            },
            .obj => |obj| {
                if (self.items_yielded >= obj.len) return null;
                const v = obj[self.items_yielded].v;
                self.items_yielded += 1;
                return v;
            },
            else => {
                // Scalar root: yield it exactly once.
                if (self.items_yielded >= 1) return null;
                self.items_yielded += 1;
                return root;
            },
        }
    }
};

// =============================================================================
// Convenience Functions
// =============================================================================

/// Parse JSON asynchronously with a callback for progress updates.
///
/// Ownership: the returned value owns its heap allocations independently of the
/// (now-destroyed) internal parser. Strings own their bytes, and numbers own
/// both their normalized `digits` and their `lexeme`. Free the returned value
/// with `json.freeAsyncValue` (re-exported from this module's `freeValue`). The
/// public `json.freeValue` frees strings/containers but treats `.num` as
/// allocation-free, which is correct for the main parser's arena-backed numbers
/// but NOT for async-produced numbers, so it would leak them.
pub fn parseAsync(
    allocator: std.mem.Allocator,
    input: []const u8,
    opts: AsyncParseOptions,
    progress_callback: ?*const fn (ParseProgress) void,
) !json.Value {
    var parser = AsyncParser.init(allocator, opts);
    defer parser.deinit();

    try parser.addInput(input);
    parser.endInput();

    while (true) {
        const result = parser.parse();

        switch (result) {
            .yielded => |progress| {
                if (progress_callback) |cb| {
                    cb(progress);
                }
            },
            .completed => |value| {
                return value;
            },
            .need_data => {
                return error.UnexpectedEof;
            },
            .err => |e| {
                return switch (e.code) {
                    .unexpected_eof => error.UnexpectedEof,
                    .unexpected_token => error.UnexpectedToken,
                    .invalid_utf8 => error.InvalidUtf8,
                    .invalid_string => error.InvalidString,
                    .invalid_escape => error.InvalidEscape,
                    .invalid_number => error.InvalidNumber,
                    .depth_exceeded => error.DepthExceeded,
                    .canceled => error.Canceled,
                    .out_of_memory => error.OutOfMemory,
                };
            },
        }
    }
}

pub const AsyncParseError = error{
    UnexpectedEof,
    UnexpectedToken,
    InvalidUtf8,
    InvalidString,
    InvalidEscape,
    InvalidNumber,
    DepthExceeded,
    Canceled,
    OutOfMemory,
};

// =============================================================================
// Tests
// =============================================================================

test "AsyncParser basic primitives" {
    const allocator = std.testing.allocator;

    // Test null
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("null");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .null);
    }

    // Test boolean
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("true");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .bool);
        try std.testing.expect(result.completed.bool == true);
    }

    // Test string
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("\"hello\"");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .str);
        try std.testing.expectEqualStrings("hello", result.completed.str);
        allocator.free(result.completed.str);
    }
}

test "AsyncParser empty containers" {
    const allocator = std.testing.allocator;

    // Empty array
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("[]");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .arr);
        try std.testing.expectEqual(@as(usize, 0), result.completed.arr.len);
    }

    // Empty object
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("{}");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .obj);
        try std.testing.expectEqual(@as(usize, 0), result.completed.obj.len);
    }
}

test "AsyncParser cancelation" {
    const allocator = std.testing.allocator;

    var parser = AsyncParser.init(allocator, .{ .yield_interval = 10 });
    defer parser.deinit();
    try parser.addInput("[1, 2, 3, 4, 5]");
    parser.endInput();

    parser.cancel();
    const result = parser.parse();
    try std.testing.expect(result == .err);
    try std.testing.expectEqual(ParseError.ErrorCode.canceled, result.err.code);
}

test "AsyncParser progress tracking" {
    const allocator = std.testing.allocator;

    var parser = AsyncParser.init(allocator, .{ .total_size = 100 });
    defer parser.deinit();
    try parser.addInput("null");
    parser.endInput();

    _ = parser.parse();
    const progress = parser.getProgress();
    try std.testing.expect(progress.bytes_processed > 0);
}

test "parseAsync convenience function" {
    const allocator = std.testing.allocator;

    const value = try parseAsync(allocator, "42", .{}, null);
    defer freeValue(allocator, value);
    try std.testing.expect(value == .num);
    // The returned number is canonically normalized and owns its storage
    // (independent of the now-deinitialized parser's input buffer).
    try std.testing.expectEqualStrings("42", value.num.digits);
    try std.testing.expectEqual(@as(i32, 0), value.num.exp10);
    try std.testing.expectEqualStrings("42", value.num.lexeme);
}

test "AsyncParser skipToNextValue" {
    const allocator = std.testing.allocator;

    // Test skipping to next value after invalid content
    {
        var parser = AsyncParser.init(allocator, .{ .recovery_mode = .skip_value });
        defer parser.deinit();

        // Position at start of invalid content, should skip to next value
        try parser.addInput("invalid, \"valid\"");
        parser.pos = 0;
        parser.skipToNextValue();

        // Should be at the start of "valid"
        try std.testing.expect(parser.pos > 0);
        try std.testing.expect(parser.input.items[parser.pos] == '"');
    }

    // Test skipping nested structures
    {
        var parser = AsyncParser.init(allocator, .{ .recovery_mode = .skip_value });
        defer parser.deinit();

        try parser.addInput("{\"nested\": [1,2,3]}, \"next\"");
        parser.pos = 0;
        parser.skipToNextValue();

        // Should skip the entire object and be at "next"
        try std.testing.expect(parser.input.items[parser.pos] == '"');
    }
}

test "AsyncParser error recovery" {
    const allocator = std.testing.allocator;

    // Test tryRecover functionality
    {
        var parser = AsyncParser.init(allocator, .{ .recovery_mode = .skip_value });
        defer parser.deinit();

        try parser.addInput("[invalid_token, true]");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .err);

        // Try to recover
        const recovered = parser.tryRecover(result.err);
        try std.testing.expect(recovered);

        // Check that error was recorded
        try std.testing.expectEqual(@as(usize, 1), parser.errors_recovered);
        try std.testing.expectEqual(@as(usize, 1), parser.getRecoveredErrors().len);

        // Parser should be at "true" now
        try std.testing.expect(parser.input.items[parser.pos] == 't');
    }

    // Test that recovery is disabled by default
    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();

        try parser.addInput("invalid, true");

        const err = ParseError{
            .code = .unexpected_token,
            .line = 1,
            .col = 1,
            .offset = 0,
            .message = "test error",
        };

        const recovered = parser.tryRecover(err);
        try std.testing.expect(!recovered);
        try std.testing.expectEqual(@as(usize, 0), parser.errors_recovered);
    }
}

// QUAL-003 (High, correctness): the async number path must build a canonically
// normalized `Number` (bare significant digits in `.digits`, decimal exponent in
// `.exp10`) that AGREES with the main `json.parse` path. Previously async set
// `.digits = lexeme` (including sign/'.'/'e') and `.exp10 = 0`, so `compare` /
// `isInteger` / `Value.eql` misbehaved (e.g. "1e2" compared wrong, "1.5" looked
// integer). This test parses the same numbers via BOTH paths and asserts the
// async-produced `Number` compares EQUAL to the main-parser `Number`.
test "AsyncParser number agrees with main parser (QUAL-003)" {
    const allocator = std.testing.allocator;

    const cases = [_][]const u8{ "1e2", "1.5", "-3.25e1", "0", "42", "100", "3.14", "-0.0", "1E10" };

    for (cases) |input| {
        // Async path.
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput(input);
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        const async_val = result.completed;
        defer freeValue(allocator, async_val);
        try std.testing.expect(async_val == .num);

        // Main parser path.
        var perr: json.ParseError = undefined;
        var doc = try json.parse(allocator, input, .{}, &perr);
        defer doc.deinit();
        try std.testing.expect(doc.root == .num);

        // The two normalized numbers must compare EQUAL (and Value.eql agrees).
        try std.testing.expectEqual(
            @as(i32, 0),
            number_mod.compare(async_val.num, doc.root.num),
        );
        try std.testing.expect(async_val.eql(doc.root));

        // The async Number is canonically normalized: digits/exp10 match the
        // main parser's, not the raw lexeme with exp10 == 0.
        try std.testing.expectEqualStrings(doc.root.num.digits, async_val.num.digits);
        try std.testing.expectEqual(doc.root.num.exp10, async_val.num.exp10);
        try std.testing.expectEqual(doc.root.num.sign, async_val.num.sign);
    }
}

// QUAL-003: isInteger must be correct on async-produced numbers.
// "1e2" (== 100) is an integer; "1.5" is not. Before the fix, "1e2" had
// exp10 == 0 with digits "1e2" (wrong) and "1.5" had digits "1.5" with
// exp10 == 0 so isInteger returned true (wrong).
test "AsyncParser isInteger correct on produced numbers (QUAL-003)" {
    const allocator = std.testing.allocator;

    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("1e2");
        parser.endInput();
        const result = parser.parse();
        try std.testing.expect(result == .completed);
        defer freeValue(allocator, result.completed);
        try std.testing.expect(result.completed == .num);
        try std.testing.expect(result.completed.num.isInteger());
    }

    {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput("1.5");
        parser.endInput();
        const result = parser.parse();
        try std.testing.expect(result == .completed);
        defer freeValue(allocator, result.completed);
        try std.testing.expect(result.completed == .num);
        try std.testing.expect(!result.completed.num.isInteger());
    }
}

// QUAL-003: numbers nested inside async-parsed containers must also be
// normalized (exercises the container free path through freeValue too).
test "AsyncParser normalizes numbers inside containers (QUAL-003)" {
    const allocator = std.testing.allocator;

    var parser = AsyncParser.init(allocator, .{});
    defer parser.deinit();
    try parser.addInput("[1e2, 1.5, -3.25e1]");
    parser.endInput();

    // Drive the parser to completion (containers complete via continueContainer).
    var result = parser.parse();
    while (result == .need_data or result == .yielded) {
        result = parser.parse();
    }
    try std.testing.expect(result == .completed);
    const arr_val = result.completed;
    defer freeValue(allocator, arr_val);
    try std.testing.expect(arr_val == .arr);
    try std.testing.expectEqual(@as(usize, 3), arr_val.arr.len);

    // Compare each element against the main parser.
    const expected = [_][]const u8{ "1e2", "1.5", "-3.25e1" };
    for (expected, arr_val.arr) |input, got| {
        try std.testing.expect(got == .num);
        var perr: json.ParseError = undefined;
        var doc = try json.parse(allocator, input, .{}, &perr);
        defer doc.deinit();
        try std.testing.expectEqual(@as(i32, 0), number_mod.compare(got.num, doc.root.num));
    }
    // 1e2 is integer, 1.5 is not.
    try std.testing.expect(arr_val.arr[0].num.isInteger());
    try std.testing.expect(!arr_val.arr[1].num.isInteger());
}

// QUAL-016 / DoS guard: max_string_len must be enforced by the async string
// scanner. A string longer than the configured limit must fail rather than
// being accepted (previously the option was declared but never read).
test "AsyncParser enforces max_string_len (QUAL-016)" {
    const allocator = std.testing.allocator;

    // 100-char string with max_string_len = 8 -> invalid_string error.
    {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(allocator);
        try input.append(allocator, '"');
        try input.appendNTimes(allocator, 'a', 100);
        try input.append(allocator, '"');

        var parser = AsyncParser.init(allocator, .{ .max_string_len = 8 });
        defer parser.deinit();
        try parser.addInput(input.items);
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .err);
        try std.testing.expectEqual(ParseError.ErrorCode.invalid_string, result.err.code);
    }

    // A short string within the limit still parses.
    {
        var parser = AsyncParser.init(allocator, .{ .max_string_len = 8 });
        defer parser.deinit();
        try parser.addInput("\"short\"");
        parser.endInput();

        const result = parser.parse();
        try std.testing.expect(result == .completed);
        try std.testing.expect(result.completed == .str);
        try std.testing.expectEqualStrings("short", result.completed.str);
        allocator.free(result.completed.str);
    }
}

// GAP-008: AsyncIterator.next must actually yield values instead of always
// returning null. It walks the parsed top-level value: array elements, object
// member values, or a single scalar.
test "AsyncIterator yields array elements (GAP-008)" {
    const allocator = std.testing.allocator;

    var iter = AsyncIterator.init(allocator, .{});
    defer iter.deinit();
    try iter.addInput("[1, 2, 3]");

    var count: usize = 0;
    var sum: usize = 0;
    while (try iter.next()) |v| {
        try std.testing.expect(v == .num);
        // Each element is a canonically-normalized integer.
        try std.testing.expect(v.num.isInteger());
        const digit = v.num.digits[0] - '0';
        sum += digit;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(usize, 6), sum);

    // Exhausted iterator keeps returning null.
    try std.testing.expect(try iter.next() == null);
}

test "AsyncIterator yields object member values (GAP-008)" {
    const allocator = std.testing.allocator;

    var iter = AsyncIterator.init(allocator, .{});
    defer iter.deinit();
    try iter.addInput("{\"a\": 1, \"b\": \"x\"}");

    const first = try iter.next();
    try std.testing.expect(first != null);
    try std.testing.expect(first.? == .num);

    const second = try iter.next();
    try std.testing.expect(second != null);
    try std.testing.expect(second.? == .str);
    try std.testing.expectEqualStrings("x", second.?.str);

    try std.testing.expect(try iter.next() == null);
}

test "AsyncIterator yields a single scalar once (GAP-008)" {
    const allocator = std.testing.allocator;

    var iter = AsyncIterator.init(allocator, .{});
    defer iter.deinit();
    try iter.addInput("42");

    const v = try iter.next();
    try std.testing.expect(v != null);
    try std.testing.expect(v.? == .num);
    try std.testing.expectEqualStrings("42", v.?.num.digits);

    try std.testing.expect(try iter.next() == null);
}

test "AsyncIterator on incomplete input yields nothing (GAP-008)" {
    const allocator = std.testing.allocator;

    var iter = AsyncIterator.init(allocator, .{});
    defer iter.deinit();
    try iter.addInput("[1, 2"); // never closed

    try std.testing.expectError(error.ParseFailed, iter.next());
}

test "SONNY-2768: AsyncParser rejects \\u escapes that are not four hex digits" {
    const allocator = std.testing.allocator;
    const bad = [_][]const u8{
        "\"\\u+041\"", "\"\\u0_41\"", "\"\\u-000\"", "\"\\u004_\"",
        "\"\\u_041\"", "\"\\u00+1\"", "\"\\u004g\"", "\"\\uG041\"",
    };
    for (bad) |in| {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput(in);
        parser.endInput();
        const result = parser.parse();
        if (result == .completed) allocator.free(result.completed.str);
        try std.testing.expect(result == .err);
        try std.testing.expectEqual(ParseError.ErrorCode.invalid_escape, result.err.code);
    }
    for ([_][]const u8{ "\"\\u00e9\"", "\"\\u00E9\"" }) |in| {
        var parser = AsyncParser.init(allocator, .{});
        defer parser.deinit();
        try parser.addInput(in);
        parser.endInput();
        const result = parser.parse();
        try std.testing.expect(result == .completed);
        defer allocator.free(result.completed.str);
        try std.testing.expectEqualStrings("\xC3\xA9", result.completed.str);
    }
}

test "SONNY-2780: async surrogate pairs form one scalar across input chunks" {
    const a = std.testing.allocator;
    var parser = AsyncParser.init(a, .{});
    defer parser.deinit();
    try parser.addInput("\"\\uD83D");
    try parser.addInput("\\uDE00\"");
    parser.endInput();
    const value = parser.parse();
    try std.testing.expect(value == .completed);
    defer a.free(value.completed.str);
    try std.testing.expectEqualStrings("😀", value.completed.str);
    for ([_][]const u8{ "\"\\uD800\"", "\"\\uDC00\"", "\"\\uD800\\u0041\"", "\"\\uD800\\uD800\"" }) |bad| {
        var invalid = AsyncParser.init(a, .{});
        defer invalid.deinit();
        try invalid.addInput(bad);
        invalid.endInput();
        const result = invalid.parse();
        if (result == .completed) a.free(result.completed.str);
        try std.testing.expect(result == .err);
        try std.testing.expectEqual(ParseError.ErrorCode.invalid_escape, result.err.code);
    }
}

test "SONNY-2780: final surrogate pair counts four decoded bytes" {
    const a = std.testing.allocator;
    for ([_]usize{ 3, 4 }) |limit| {
        var parser = AsyncParser.init(a, .{ .max_string_len = limit });
        defer parser.deinit();
        try parser.addInput("\"\\uD83D\\uDE00\"");
        parser.endInput();
        const result = parser.parse();
        defer if (result == .completed) a.free(result.completed.str);
        if (limit == 3) {
            try std.testing.expect(result == .err);
            try std.testing.expectEqual(ParseError.ErrorCode.invalid_string, result.err.code);
        } else {
            try std.testing.expect(result == .completed);
            try std.testing.expectEqualStrings("😀", result.completed.str);
        }
    }
}

/// Documents, valid and invalid, on which both parsers must agree.
const corpus = [_][]const u8{
    "null",                           "true",                                "false",                                                   "42",
    "-0.5e+10",                       "\"a\\n\\u0041\\uD83D\\uDE00\"",       " [ ] ",                                                   "{}",
    "[[],{},[[]],{\"a\":{}}]",        "[1,[2,[3,[4,[5,[6,[7,[8,[9]]]]]]]]]", "{\"a\":[1,2],\"b\":{\"c\":[{\"d\":null}]},\"e\":\"]}\"}", "[{\"a\":1},{\"b\":[]},[2,{}]]",
    "{\"a\\\"b\":{\"c\":1},\"d\":2}", "\xEF\xBB\xBF[1]",                     "\"\xC3\xA9\"",                                            "",
    " ",                              "{",                                   "[",                                                       "{\"a\"",
    "{\"a\":",                        "[1,",                                 "[1,]",                                                    "{\"a\":1,}",
    "[1 2]",                          "[,1]",                                "{1:2}",                                                   "{\"a\" 1}",
    "[1}",                            "{\"a\":1]",                           "]",                                                       "[1] 2",
    "{} x",                           "[] ]",                                "1 2",                                                     "nul",
    "nulll",                          "tru",                                 "01",                                                      "1.",
    "-",                              "1e",                                  "\"abc",                                                   "\"\\",
    "\"\\u00",                        "\"\\uD83D\"",                         "\"\\x\"",                                                 "\"\x01\"",
    "\"\xFF\"",                       "\"\xC3",                              "{\"a\":1,\"a\":2}",                                       "[\"\xE2\x82\"]",
    "[1]\n",                          "\xEF\xBB",                            "'a'",                                                     "[/**/1]",
};

/// Feed `input` in the parts that end at `first` and `second`.
fn parseInParts(a: std.mem.Allocator, input: []const u8, first: usize, second: usize, opts: AsyncParseOptions) AsyncParseResult {
    var parser = AsyncParser.init(a, opts);
    defer parser.deinit();
    var result: AsyncParseResult = .{ .need_data = 1 };
    for ([_][]const u8{ input[0..first], input[first..second], input[second..] }, 0..) |part, i| {
        if (result == .completed) freeValue(a, result.completed);
        // More input after a value: both together are one document here.
        if (result != .need_data) parser.reset();
        const from = if (result == .need_data) part else input[0..if (i == 1) second else input.len];
        parser.addInput(from) catch return .{ .need_data = 0 };
        if (i == 2) parser.endInput();
        result = parser.parse();
        while (result == .yielded) result = parser.parse();
    }
    return result;
}

test "SONNY-8483: both parsers agree however the input is split" {
    const a = std.testing.allocator;
    for (corpus) |input| {
        errdefer std.debug.print("input: {s}\n", .{input});
        var err = json.ParseError.init();
        var expected: ?json.Document = json.parse(a, input, .{}, &err) catch null;
        defer if (expected) |*doc| doc.deinit();
        for (0..input.len + 1) |first| for (first..input.len + 1) |second| for ([_]usize{ 1, 4096 }) |interval| {
            const result = parseInParts(a, input, first, second, .{ .yield_interval = interval });
            defer if (result == .completed) freeValue(a, result.completed);
            if (expected) |doc| {
                try std.testing.expect(result == .completed);
                try std.testing.expect(result.completed.eql(doc.root));
            } else {
                try std.testing.expect(result == .err);
            }
        };
        const whole = parseAsync(a, input, .{}, null) catch null;
        defer if (whole) |value| freeValue(a, value);
        try std.testing.expectEqual(expected != null, whole != null);
    }
}

test "SONNY-8483: both parsers have the same limits" {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u8, AsyncParseOptions, ?ParseError.ErrorCode }{
        .{ "[[[1]]]", .{ .max_depth = 3 }, null },
        .{ "[[[]]]", .{ .max_depth = 2 }, .depth_exceeded },
        .{ "[[[[1]]]]", .{ .max_depth = 2 }, .depth_exceeded },
        .{ "[1,2]", .{ .max_bytes = 5 }, null },
        .{ "[1,2]", .{ .max_bytes = 4 }, .unexpected_token },
        .{ "[1,2]", .{ .max_nodes = 3 }, null },
        .{ "[1,2]", .{ .max_nodes = 2 }, .unexpected_token },
        .{ "{\"abc\":1}", .{ .max_string_len = 2 }, .invalid_string },
    };
    for (cases) |case| {
        const input, const opts, const code = case;
        errdefer std.debug.print("input: {s}\n", .{input});
        var err = json.ParseError.init();
        var doc: ?json.Document = json.parse(a, input, .{ .max_depth = opts.max_depth, .max_bytes = opts.max_bytes, .max_nodes = opts.max_nodes }, &err) catch null;
        defer if (doc) |*d| d.deinit();
        if (code != .invalid_string) try std.testing.expectEqual(code == null, doc != null);
        const result = parseInParts(a, input, 2, 3, opts);
        defer if (result == .completed) freeValue(a, result.completed);
        if (code) |expected| {
            try std.testing.expect(result == .err);
            try std.testing.expectEqual(expected, result.err.code);
        } else {
            try std.testing.expect(result == .completed);
        }
    }
}

test "SONNY-8483: the async parser frees everything when memory runs out" {
    const Run = struct {
        fn run(a: std.mem.Allocator) !void {
            const value = try parseAsync(a, "{\"a\":[1,{\"b\":\"c\"},[]],\"d\":\"\\u0041\"}", .{}, null);
            freeValue(a, value);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.run, .{});
}

test "SONNY-8483: the async parser goes on after recovered errors" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "[1, x, 3]", "[1,3]", 1 },
        .{ "[x, 2, y, 4, z]", "[2,4]", 3 },
        .{ "[x]", "[]", 1 },
    }) |case| {
        const input, const expected, const errors = case;
        var parser = AsyncParser.init(a, .{ .recovery_mode = .skip_value });
        defer parser.deinit();
        try parser.addInput(input);
        parser.endInput();
        var result = parser.parse();
        while (result == .err and parser.tryRecover(result.err)) result = parser.parse();
        try std.testing.expect(result == .completed);
        defer freeValue(a, result.completed);
        try std.testing.expectEqual(errors, parser.errors_recovered);
        var err = json.ParseError.init();
        var doc = try json.parse(a, expected, .{}, &err);
        defer doc.deinit();
        try std.testing.expect(result.completed.eql(doc.root));
    }
}

test "SONNY-8483: the async parser takes one document after another" {
    const a = std.testing.allocator;
    var parser = AsyncParser.init(a, .{});
    defer parser.deinit();
    for ([_][]const u8{ "[1]", "{\"a\":[]}", "\"b\"" }) |input| {
        try parser.addInput(input);
        const result = parser.parse();
        try std.testing.expect(result == .completed);
        freeValue(a, result.completed);
        try std.testing.expect(parser.parse() == .need_data);
    }
}

test "SONNY-8483: error recovery takes time linear in the input" {
    const a = std.testing.allocator;
    // 100,000 errors; each recovery parses the document again.
    const input = try a.alloc(u8, 400_005);
    defer a.free(input);
    for (input, 0..) |*c, i| c.* = ",x,1"[i % 4];
    input[0] = '[';
    input[input.len - 1] = ']';
    var parser = AsyncParser.init(a, .{ .recovery_mode = .skip_value });
    defer parser.deinit();
    for (0..2) |_| {
        try parser.addInput(input);
        parser.endInput();
        // Yields included, so that the loop ends without a limit as well
        var result = parser.parse();
        for (0..20_000) |_| {
            switch (result) {
                .yielded => {},
                .err => |e| if (!parser.tryRecover(e)) break,
                else => return error.TestUnexpectedResult,
            }
            result = parser.parse();
        }
        try std.testing.expect(result == .err);
        try std.testing.expect(!parser.tryRecover(result.err));
        // It stays failed, and errors beyond the limit are not recorded.
        try std.testing.expect(parser.parse() == .err);
        try std.testing.expect(parser.errors_recovered > 50 and parser.errors_recovered < 200);
        try std.testing.expectEqual(parser.errors_recovered, parser.getRecoveredErrors().len);
        parser.reset();
    }

    // A thousand errors in a small document are no problem.
    try parser.addInput(input[0..4000]);
    try parser.addInput("]");
    parser.endInput();
    var result = parser.parse();
    while (result != .completed) : (result = parser.parse()) {
        if (result == .err) try std.testing.expect(parser.tryRecover(result.err));
    }
    defer freeValue(a, result.completed);
    try std.testing.expectEqual(1000, parser.errors_recovered);
}

test "SONNY-8483: recovery removes whole members and items" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"role\":x,\"admin\":false}", "{\"admin\":false}" },
        .{ "{\"a\":1,\"role\":x}", "{\"a\":1}" },
        .{ "{\"role\":x}", "{}" },
        .{ "{\"a\":1 \"b\":2,\"c\":3}", "{\"c\":3}" },
        .{ "{\"a\" 1,\"c\":3}", "{\"c\":3}" },
        .{ "{x:1,\"c\":3}", "{\"c\":3}" },
        .{ "{\"a\":\"\\x,\\\"\",\"c\":3}", "{\"c\":3}" },
        .{ "{\"a\":{\"b\":x,\"c\":2},\"d\":[{\"e\":x},4]}", "{\"a\":{\"c\":2},\"d\":[{},4]}" },
        .{ "[1 2,3]", "[3]" },
        .{ "[1,,2]", "[1,2]" },
        .{ "[1,2,]", "[1,2]" },
        // Outside of a container there is nothing to remove.
        .{ "1,2", null },
        .{ "{\"a\":[1,}", null },
    }) |case| {
        const input, const want = case;
        errdefer std.debug.print("input: {s}\n", .{input});
        var parser = AsyncParser.init(a, .{ .recovery_mode = .skip_value });
        defer parser.deinit();
        try parser.addInput(input);
        parser.endInput();
        var result = parser.parse();
        while (result == .err and parser.tryRecover(result.err)) result = parser.parse();
        defer if (result == .completed) freeValue(a, result.completed);
        try std.testing.expectEqual(want != null, result == .completed);
        var err = json.ParseError.init();
        var doc = try json.parse(a, want orelse continue, .{}, &err);
        defer doc.deinit();
        try std.testing.expect(result.completed.eql(doc.root));
    }
}

test "SONNY-8483: the async parser counts lines and columns up to the largest number" {
    const max = std.math.maxInt(u32);
    var parser = AsyncParser.init(std.testing.allocator, .{});
    defer parser.deinit();
    try parser.addInput("  \n [1,\n2]");
    parser.line = max;
    parser.col = max;
    const result = parser.parse();
    defer if (result == .completed) freeValue(std.testing.allocator, result.completed);
    try std.testing.expect(result == .completed);
}

test "SONNY-8483: only recovered errors count, and limits are none of them" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, AsyncParseOptions, usize }{
        // The array has no end.
        .{ "{\"a\":[1,}", .{}, 0 },
        .{ "[x,{\"a\":[1,}]", .{}, 1 },
        .{ "[1,2,3]", .{ .max_nodes = 3 }, 0 },
        .{ "[1,[[2]],3]", .{ .max_depth = 2 }, 0 },
        .{ "[1,\"abc\",3]", .{ .max_string_len = 2 }, 0 },
        .{ "[1,2,3]", .{ .max_bytes = 6 }, 0 },
        .{ "[x,2,3]", .{ .max_nodes = 2 }, 1 },
    }) |case| {
        const input, const options, const recovered = case;
        errdefer std.debug.print("input: {s}\n", .{input});
        var opts = options;
        opts.recovery_mode = .skip_value;
        var parser = AsyncParser.init(a, opts);
        defer parser.deinit();
        try parser.addInput(input);
        parser.endInput();
        var result = parser.parse();
        while (result == .err and parser.tryRecover(result.err)) result = parser.parse();
        defer if (result == .completed) freeValue(a, result.completed);
        try std.testing.expect(result == .err);
        try std.testing.expectEqual(recovered, parser.errors_recovered);
        try std.testing.expectEqual(recovered, parser.getRecoveredErrors().len);

        // Nothing of this stays.
        parser.reset();
        try parser.addInput("[x]");
        parser.endInput();
        result = parser.parse();
        try std.testing.expect(parser.tryRecover(result.err));
    }
}

test "SONNY-8483: AsyncIterator tells an error from the end" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "[1, 2", "[1, x]", "", "{\"a\":1,}" }) |input| {
        var iter = AsyncIterator.init(a, .{});
        defer iter.deinit();
        try iter.addInput(input);
        for (0..2) |_| try std.testing.expectError(error.ParseFailed, iter.next());
        try std.testing.expect(iter.parser.last_error != null);
    }
    var iter = AsyncIterator.init(a, .{});
    defer iter.deinit();
    try iter.addInput("[]");
    for (0..2) |_| try std.testing.expectEqual(null, try iter.next());
}
