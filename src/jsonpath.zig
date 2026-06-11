// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! JSONPath Query Language
//!
//! Implements JSONPath for querying JSON documents.
//! Syntax based on Stefan Goessner's JSONPath specification.
//!
//! Supported operators:
//! - `$` - Root element
//! - `.name` or `['name']` - Child element
//! - `..` - Recursive descent
//! - `*` - Wildcard (all children)
//! - `[n]` - Array index
//! - `[start:end]` or `[start:end:step]` - Array slice
//! - `[?(@.field == value)]` - Filter expression
//! - `[name1,name2]` - Union of names

const std = @import("std");
const json = @import("json.zig");

const Value = json.Value;
const Member = json.Member;

/// JSONPath query error
pub const PathError = error{
    InvalidPath,
    SyntaxError,
    OutOfMemory,
    MaxDepthExceeded,
};

/// Maximum recursion depth for query evaluation over an arbitrary `Value`.
/// Bounds `executeQuery`/`recursiveDescend` recursion (which otherwise tracks
/// the instance tree depth) so a deeply-nested document or query returns
/// `error.MaxDepthExceeded` instead of overflowing the native stack.
/// Mirrors the parser's default `ParseOptions.max_depth` (256).
pub const max_query_depth: u32 = 256;

/// Result of a JSONPath query - a list of matched values
pub const QueryResult = struct {
    values: []const Value,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *QueryResult) void {
        self.allocator.free(self.values);
    }
};

/// Execute a JSONPath query on a JSON value
pub fn query(allocator: std.mem.Allocator, root: Value, path: []const u8) PathError!QueryResult {
    // Use an arena for internal parsing allocations (union indices/names)
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var results: std.ArrayList(Value) = .empty;
    errdefer results.deinit(allocator);

    // Parse and execute the path using arena for temporary allocations
    var parser = PathParser.init(path);
    try executeQuery(arena.allocator(), allocator, root, root, &parser, &results, 0);

    return .{
        .values = try results.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Path segment types
const SegmentType = enum {
    root, // $
    child, // .name or ['name']
    recursive, // ..
    wildcard, // *
    index, // [n]
    slice, // [start:end:step]
    filter, // [?(...)]
    union_seg, // [a,b,c]
};

const Segment = struct {
    seg_type: SegmentType,
    name: ?[]const u8 = null,
    index: ?i64 = null,
    slice_start: ?i64 = null,
    slice_end: ?i64 = null,
    slice_step: ?i64 = null,
    filter_expr: ?[]const u8 = null,
    union_names: ?[]const []const u8 = null,
    union_indices: ?[]const i64 = null,
};

/// Parser for JSONPath expressions
const PathParser = struct {
    path: []const u8,
    pos: usize,

    fn init(path: []const u8) PathParser {
        return .{ .path = path, .pos = 0 };
    }

    fn peek(self: *PathParser) ?u8 {
        if (self.pos >= self.path.len) return null;
        return self.path[self.pos];
    }

    fn advance(self: *PathParser) ?u8 {
        if (self.pos >= self.path.len) return null;
        const c = self.path[self.pos];
        self.pos += 1;
        return c;
    }

    fn nextSegment(self: *PathParser, allocator: std.mem.Allocator) PathError!?Segment {
        const c = self.peek() orelse return null;

        if (c == '$') {
            _ = self.advance();
            return .{ .seg_type = .root };
        }

        if (c == '.') {
            _ = self.advance();
            // Check for recursive descent
            if (self.peek() == '.') {
                _ = self.advance();
                return .{ .seg_type = .recursive };
            }
            // Check for wildcard
            if (self.peek() == '*') {
                _ = self.advance();
                return .{ .seg_type = .wildcard };
            }
            // Regular child
            const name = self.readIdentifier();
            if (name.len == 0) return error.SyntaxError;
            return .{ .seg_type = .child, .name = name };
        }

        if (c == '[') {
            _ = self.advance();
            return self.parseBracket(allocator);
        }

        // Bare identifier (implicit child)
        const name = self.readIdentifier();
        if (name.len > 0) {
            return .{ .seg_type = .child, .name = name };
        }

        return error.SyntaxError;
    }

    fn parseBracket(self: *PathParser, allocator: std.mem.Allocator) PathError!?Segment {
        const start = self.pos;

        // Check for filter
        if (self.peek() == '?') {
            _ = self.advance();
            if (self.peek() != '(') return error.SyntaxError;
            _ = self.advance();

            // Find matching paren
            var depth: u32 = 1;
            const expr_start = self.pos;
            while (self.pos < self.path.len and depth > 0) {
                const ch = self.path[self.pos];
                if (ch == '(') depth += 1;
                if (ch == ')') depth -= 1;
                self.pos += 1;
            }
            if (depth != 0) return error.SyntaxError;

            const expr = self.path[expr_start .. self.pos - 1];

            if (self.peek() != ']') return error.SyntaxError;
            _ = self.advance();

            return .{ .seg_type = .filter, .filter_expr = expr };
        }

        // Check for wildcard
        if (self.peek() == '*') {
            _ = self.advance();
            if (self.peek() != ']') return error.SyntaxError;
            _ = self.advance();
            return .{ .seg_type = .wildcard };
        }

        // Read the entire content until ] (handling quoted strings properly)
        var content_end = self.pos;
        var in_quotes: ?u8 = null;
        while (content_end < self.path.len) {
            const ch = self.path[content_end];
            if (in_quotes) |quote| {
                if (ch == quote) {
                    in_quotes = null;
                }
            } else {
                if (ch == '\'' or ch == '"') {
                    in_quotes = ch;
                } else if (ch == ']') {
                    break;
                }
            }
            content_end += 1;
        }

        const content = self.path[start..content_end];
        self.pos = content_end;

        if (self.peek() != ']') return error.SyntaxError;
        _ = self.advance();

        // Check for slice (contains : outside quotes)
        if (containsOutsideQuotes(content, ':')) {
            return self.parseSlice(content);
        }

        // Check for union (contains , outside quotes)
        if (containsOutsideQuotes(content, ',')) {
            return self.parseUnion(allocator, content);
        }

        // Single quoted string
        const trimmed = std.mem.trim(u8, content, " \t");
        if (trimmed.len >= 2 and (trimmed[0] == '\'' or trimmed[0] == '"') and
            trimmed[trimmed.len - 1] == trimmed[0])
        {
            return .{ .seg_type = .child, .name = trimmed[1 .. trimmed.len - 1] };
        }

        // Simple index
        const idx = std.fmt.parseInt(i64, trimmed, 10) catch return error.SyntaxError;
        return .{ .seg_type = .index, .index = idx };
    }

    fn containsOutsideQuotes(content: []const u8, char: u8) bool {
        var in_quotes: ?u8 = null;
        for (content) |ch| {
            if (in_quotes) |quote| {
                if (ch == quote) {
                    in_quotes = null;
                }
            } else {
                if (ch == '\'' or ch == '"') {
                    in_quotes = ch;
                } else if (ch == char) {
                    return true;
                }
            }
        }
        return false;
    }

    fn parseSlice(self: *PathParser, content: []const u8) PathError!?Segment {
        _ = self;
        var seg = Segment{ .seg_type = .slice };

        var parts = std.mem.splitScalar(u8, content, ':');

        // Start
        if (parts.next()) |p| {
            if (p.len > 0) {
                seg.slice_start = std.fmt.parseInt(i64, p, 10) catch return error.SyntaxError;
            }
        }

        // End
        if (parts.next()) |p| {
            if (p.len > 0) {
                seg.slice_end = std.fmt.parseInt(i64, p, 10) catch return error.SyntaxError;
            }
        }

        // Step
        if (parts.next()) |p| {
            if (p.len > 0) {
                const parsed = std.fmt.parseInt(i64, p, 10) catch return error.SyntaxError;
                // Zero step is invalid (would never advance) (QUAL-0028).
                if (parsed == 0) return error.SyntaxError;
                seg.slice_step = parsed;
            }
        }

        return seg;
    }

    fn parseUnion(self: *PathParser, allocator: std.mem.Allocator, content: []const u8) PathError!?Segment {
        _ = self;
        var seg = Segment{ .seg_type = .union_seg };

        // Split by comma
        var parts = std.mem.splitScalar(u8, content, ',');

        // First pass: determine if all indices or all names
        var all_indices = true;
        var all_names = true;
        var count: usize = 0;

        var check_parts = std.mem.splitScalar(u8, content, ',');
        while (check_parts.next()) |p| {
            const trimmed = std.mem.trim(u8, p, " \t");
            if (trimmed.len == 0) continue;
            count += 1;

            // Check if it's a quoted string
            if ((trimmed[0] == '\'' or trimmed[0] == '"') and trimmed.len > 2 and
                trimmed[trimmed.len - 1] == trimmed[0])
            {
                all_indices = false;
            } else if (std.fmt.parseInt(i64, trimmed, 10)) |_| {
                all_names = false;
            } else |_| {
                // Unquoted string - treat as name
                all_indices = false;
            }
        }

        if (count == 0) return error.SyntaxError;

        // Parse based on type
        if (all_indices) {
            var indices = allocator.alloc(i64, count) catch return error.OutOfMemory;
            var i: usize = 0;
            while (parts.next()) |p| {
                const trimmed = std.mem.trim(u8, p, " \t");
                if (trimmed.len == 0) continue;
                indices[i] = std.fmt.parseInt(i64, trimmed, 10) catch {
                    allocator.free(indices);
                    return error.SyntaxError;
                };
                i += 1;
            }
            seg.union_indices = indices;
        } else {
            var names = allocator.alloc([]const u8, count) catch return error.OutOfMemory;
            var i: usize = 0;
            while (parts.next()) |p| {
                const trimmed = std.mem.trim(u8, p, " \t");
                if (trimmed.len == 0) continue;

                // Check for quoted string
                if ((trimmed[0] == '\'' or trimmed[0] == '"') and trimmed.len > 2 and
                    trimmed[trimmed.len - 1] == trimmed[0])
                {
                    names[i] = trimmed[1 .. trimmed.len - 1];
                } else {
                    // Unquoted - could be a name or an index
                    // If it's an index, treat as name anyway (mixed union)
                    names[i] = trimmed;
                }
                i += 1;
            }
            seg.union_names = names;
        }

        return seg;
    }

    fn readIdentifier(self: *PathParser) []const u8 {
        const start = self.pos;
        while (self.peek()) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
                _ = self.advance();
            } else {
                break;
            }
        }
        return self.path[start..self.pos];
    }
};

/// Execute query recursively
/// arena_alloc: temporary allocator for parsing (e.g., union indices)
/// result_alloc: allocator for results list
fn executeQuery(
    arena_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    root: Value,
    current: Value,
    parser: *PathParser,
    results: *std.ArrayList(Value),
    depth: u32,
) PathError!void {
    if (depth > max_query_depth) return error.MaxDepthExceeded;

    const segment = try parser.nextSegment(arena_alloc) orelse {
        // No more segments - add current to results
        try results.append(result_alloc, current);
        return;
    };

    switch (segment.seg_type) {
        .root => {
            try executeQuery(arena_alloc, result_alloc, root, root, parser, results, depth + 1);
        },
        .child => {
            if (current == .obj) {
                for (current.obj) |m| {
                    if (std.mem.eql(u8, m.k, segment.name.?)) {
                        // Save parser state and recurse
                        const saved_pos = parser.pos;
                        try executeQuery(arena_alloc, result_alloc, root, m.v, parser, results, depth + 1);
                        parser.pos = saved_pos;
                    }
                }
            }
        },
        .wildcard => {
            if (current == .obj) {
                for (current.obj) |m| {
                    const saved_pos = parser.pos;
                    try executeQuery(arena_alloc, result_alloc, root, m.v, parser, results, depth + 1);
                    parser.pos = saved_pos;
                }
            } else if (current == .arr) {
                for (current.arr) |item| {
                    const saved_pos = parser.pos;
                    try executeQuery(arena_alloc, result_alloc, root, item, parser, results, depth + 1);
                    parser.pos = saved_pos;
                }
            }
        },
        .index => {
            if (current == .arr) {
                const arr = current.arr;
                // Resolve (possibly negative) index without overflowing on
                // `-minInt(i64)`: out-of-range → no match (QUAL-0024).
                if (resolveIndex(segment.index.?, arr.len)) |uidx| {
                    const saved_pos = parser.pos;
                    try executeQuery(arena_alloc, result_alloc, root, arr[uidx], parser, results, depth + 1);
                    parser.pos = saved_pos;
                }
            }
        },
        .slice => {
            if (current == .arr) {
                const arr = current.arr;
                const len: i64 = @intCast(arr.len);

                const step = segment.slice_step orelse 1;
                // Zero step is rejected at parse time; guard defensively.
                if (step == 0) return error.SyntaxError;

                if (step > 0) {
                    var start = segment.slice_start orelse 0;
                    var end = segment.slice_end orelse len;

                    // Handle negative indices
                    if (start < 0) start = len + start;
                    if (end < 0) end = len + end;

                    // Clamp
                    start = @max(0, @min(start, len));
                    end = @max(0, @min(end, len));

                    var i = start;
                    while (i < end) {
                        const saved_pos = parser.pos;
                        try executeQuery(arena_alloc, result_alloc, root, arr[@intCast(i)], parser, results, depth + 1);
                        parser.pos = saved_pos;
                        // Overflow-safe advance (SEC-0017): stop instead of panicking.
                        i = std.math.add(i64, i, step) catch break;
                    }
                } else {
                    // Negative step → reverse iteration per RFC 9535 (QUAL-0028).
                    // Defaults differ for reverse: start=len-1, end=-1 (exclusive).
                    var start = segment.slice_start orelse (len - 1);
                    var end = segment.slice_end orelse -1;

                    // Handle negative indices (only when an explicit bound was given).
                    if (segment.slice_start) |s| {
                        if (s < 0) start = len + s;
                    }
                    if (segment.slice_end) |e| {
                        if (e < 0) end = len + e;
                    }

                    // Clamp start into [-1, len-1]; end into [-1, len-1].
                    start = @max(@as(i64, -1), @min(start, len - 1));
                    end = @max(@as(i64, -1), @min(end, len - 1));

                    var i = start;
                    while (i > end) {
                        if (i >= 0 and i < len) {
                            const saved_pos = parser.pos;
                            try executeQuery(arena_alloc, result_alloc, root, arr[@intCast(i)], parser, results, depth + 1);
                            parser.pos = saved_pos;
                        }
                        // Overflow-safe advance (step < 0): stop instead of panicking.
                        i = std.math.add(i64, i, step) catch break;
                    }
                }
            }
        },
        .recursive => {
            // Get next segment to know what we're looking for
            const next_seg = try parser.nextSegment(arena_alloc);
            if (next_seg) |seg| {
                try recursiveDescend(arena_alloc, result_alloc, root, current, seg, parser, results, depth + 1);
            }
        },
        .filter => {
            if (current == .arr) {
                for (current.arr) |item| {
                    if (try evaluateFilter(item, segment.filter_expr.?)) {
                        const saved_pos = parser.pos;
                        try executeQuery(arena_alloc, result_alloc, root, item, parser, results, depth + 1);
                        parser.pos = saved_pos;
                    }
                }
            }
        },
        .union_seg => {
            // Handle index-based unions
            if (segment.union_indices) |indices| {
                if (current == .arr) {
                    const arr = current.arr;
                    for (indices) |idx| {
                        // Overflow-safe negative-index resolution (QUAL-0024).
                        if (resolveIndex(idx, arr.len)) |actual_idx| {
                            const saved_pos = parser.pos;
                            try executeQuery(arena_alloc, result_alloc, root, arr[actual_idx], parser, results, depth + 1);
                            parser.pos = saved_pos;
                        }
                    }
                }
            }
            // Handle name-based unions
            if (segment.union_names) |names| {
                if (current == .obj) {
                    for (names) |name| {
                        for (current.obj) |m| {
                            if (std.mem.eql(u8, m.k, name)) {
                                const saved_pos = parser.pos;
                                try executeQuery(arena_alloc, result_alloc, root, m.v, parser, results, depth + 1);
                                parser.pos = saved_pos;
                                break;
                            }
                        }
                    }
                } else if (current == .arr) {
                    // Try to parse names as indices for arrays
                    const arr = current.arr;
                    for (names) |name| {
                        if (std.fmt.parseInt(i64, name, 10)) |idx| {
                            // Overflow-safe negative-index resolution (QUAL-0024).
                            if (resolveIndex(idx, arr.len)) |actual_idx| {
                                const saved_pos = parser.pos;
                                try executeQuery(arena_alloc, result_alloc, root, arr[actual_idx], parser, results, depth + 1);
                                parser.pos = saved_pos;
                            }
                        } else |_| {
                            // Not a valid index, skip
                        }
                    }
                }
            }
        },
    }
}

/// Resolve a (possibly negative) array index to an in-bounds `usize`, or `null`
/// when it falls outside `[0, len)`. Negative indices count from the end.
/// Uses `i128` for the negation so `minInt(i64)` cannot overflow (QUAL-0024).
fn resolveIndex(idx: i64, len: usize) ?usize {
    const len_i: i128 = @intCast(len);
    const resolved: i128 = if (idx < 0) len_i + @as(i128, idx) else @as(i128, idx);
    if (resolved < 0 or resolved >= len_i) return null;
    return @intCast(resolved);
}

/// Recursive descent - search all descendants
fn recursiveDescend(
    arena_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    root: Value,
    current: Value,
    target: Segment,
    parser: *PathParser,
    results: *std.ArrayList(Value),
    depth: u32,
) PathError!void {
    // Bound recursion over arbitrary instance depth (SEC-0011).
    if (depth > max_query_depth) return error.MaxDepthExceeded;

    // Check current level
    switch (target.seg_type) {
        .child => {
            if (current == .obj) {
                for (current.obj) |m| {
                    if (std.mem.eql(u8, m.k, target.name.?)) {
                        const saved_pos = parser.pos;
                        try executeQuery(arena_alloc, result_alloc, root, m.v, parser, results, depth + 1);
                        parser.pos = saved_pos;
                    }
                }
            }
        },
        .wildcard => {
            if (current == .obj) {
                for (current.obj) |m| {
                    const saved_pos = parser.pos;
                    try executeQuery(arena_alloc, result_alloc, root, m.v, parser, results, depth + 1);
                    parser.pos = saved_pos;
                }
            } else if (current == .arr) {
                for (current.arr) |item| {
                    const saved_pos = parser.pos;
                    try executeQuery(arena_alloc, result_alloc, root, item, parser, results, depth + 1);
                    parser.pos = saved_pos;
                }
            }
        },
        else => {},
    }

    // Recurse into children
    if (current == .obj) {
        for (current.obj) |m| {
            try recursiveDescend(arena_alloc, result_alloc, root, m.v, target, parser, results, depth + 1);
        }
    } else if (current == .arr) {
        for (current.arr) |item| {
            try recursiveDescend(arena_alloc, result_alloc, root, item, target, parser, results, depth + 1);
        }
    }
}

/// Evaluate a filter expression against `item`.
///
/// Returns whether `item` matches. A syntactically-malformed or unsupported
/// filter returns `error.SyntaxError` rather than silently matching every
/// element (QUAL-0028).
fn evaluateFilter(item: Value, expr: []const u8) PathError!bool {
    // Simple filter parser for common patterns:
    // @.field == value
    // @.field != value
    // @.field > value
    // @.field < value
    // @.field >= value
    // @.field <= value

    var e = expr;

    // Skip leading whitespace
    while (e.len > 0 and e[0] == ' ') e = e[1..];

    // Must start with @ (malformed otherwise — do NOT match-all).
    if (e.len == 0 or e[0] != '@') return error.SyntaxError;
    e = e[1..];

    // Must have .field
    if (e.len == 0 or e[0] != '.') return error.SyntaxError;
    e = e[1..];

    // Read field name
    var field_end: usize = 0;
    while (field_end < e.len and (std.ascii.isAlphanumeric(e[field_end]) or e[field_end] == '_')) {
        field_end += 1;
    }
    const field_name = e[0..field_end];
    if (field_name.len == 0) return error.SyntaxError;
    e = e[field_end..];

    // Skip whitespace
    while (e.len > 0 and e[0] == ' ') e = e[1..];

    // Get operator
    var op: []const u8 = "";
    if (e.len >= 2) {
        if (std.mem.eql(u8, e[0..2], "==")) {
            op = "==";
            e = e[2..];
        } else if (std.mem.eql(u8, e[0..2], "!=")) {
            op = "!=";
            e = e[2..];
        } else if (std.mem.eql(u8, e[0..2], ">=")) {
            op = ">=";
            e = e[2..];
        } else if (std.mem.eql(u8, e[0..2], "<=")) {
            op = "<=";
            e = e[2..];
        } else if (e[0] == '>') {
            op = ">";
            e = e[1..];
        } else if (e[0] == '<') {
            op = "<";
            e = e[1..];
        }
    }

    // No recognizable operator → malformed (e.g. `@.x ==` with no rhs, or
    // a bare `@.x` existence test we do not support). Reject, don't match-all.
    if (op.len == 0) return error.SyntaxError;

    // Skip whitespace
    while (e.len > 0 and e[0] == ' ') e = e[1..];

    // Get value to compare
    const compare_value = std.mem.trim(u8, e, " ");

    // An operator with no right-hand operand is malformed (e.g. `@.x ==`).
    if (compare_value.len == 0) return error.SyntaxError;

    // Get field value from item
    if (item != .obj) return false;

    var field_value: ?Value = null;
    for (item.obj) |m| {
        if (std.mem.eql(u8, m.k, field_name)) {
            field_value = m.v;
            break;
        }
    }

    if (field_value == null) return false;

    // Compare based on operator
    return compareValues(field_value.?, compare_value, op);
}

fn compareValues(field: Value, compare_str: []const u8, op: []const u8) bool {
    // String comparison
    if (compare_str.len >= 2 and (compare_str[0] == '\'' or compare_str[0] == '"')) {
        const str_val = compare_str[1 .. compare_str.len - 1];
        if (field != .str) return false;

        if (std.mem.eql(u8, op, "==")) return std.mem.eql(u8, field.str, str_val);
        if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, field.str, str_val);
        return false;
    }

    // Numeric comparison
    const num = std.fmt.parseFloat(f64, compare_str) catch return false;
    if (field != .num) return false;

    const field_num = std.fmt.parseFloat(f64, field.num.lexeme) catch return false;

    if (std.mem.eql(u8, op, "==")) return field_num == num;
    if (std.mem.eql(u8, op, "!=")) return field_num != num;
    if (std.mem.eql(u8, op, ">")) return field_num > num;
    if (std.mem.eql(u8, op, "<")) return field_num < num;
    if (std.mem.eql(u8, op, ">=")) return field_num >= num;
    if (std.mem.eql(u8, op, "<=")) return field_num <= num;

    return false;
}

// ============================================================================
// Tests
// ============================================================================

test "jsonpath root" {
    const allocator = std.testing.allocator;

    const input = "{\"a\":1}";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expect(result.values[0] == .obj);
}

test "jsonpath child" {
    const allocator = std.testing.allocator;

    const input = "{\"name\":\"Alice\",\"age\":30}";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$.name");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("Alice", result.values[0].str);
}

test "jsonpath array index" {
    const allocator = std.testing.allocator;

    const input = "[1,2,3,4,5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[2]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("3", result.values[0].num.lexeme);
}

test "jsonpath negative index" {
    const allocator = std.testing.allocator;

    const input = "[1,2,3,4,5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[-1]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("5", result.values[0].num.lexeme);
}

test "jsonpath wildcard" {
    const allocator = std.testing.allocator;

    const input = "{\"a\":1,\"b\":2,\"c\":3}";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$.*");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 3), result.values.len);
}

test "jsonpath slice" {
    const allocator = std.testing.allocator;

    const input = "[0,1,2,3,4,5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[1:4]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 3), result.values.len);
}

test "jsonpath nested" {
    const allocator = std.testing.allocator;

    const input =
        \\{"store":{"book":[{"title":"A"},{"title":"B"}]}}
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$.store.book[0].title");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("A", result.values[0].str);
}

test "jsonpath recursive descent" {
    const allocator = std.testing.allocator;

    const input =
        \\{"a":{"b":{"name":"deep"}},"name":"shallow"}
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$..name");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 2), result.values.len);
}

test "jsonpath filter" {
    const allocator = std.testing.allocator;

    const input =
        \\[{"name":"Alice","age":30},{"name":"Bob","age":25}]
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[?(@.age > 27)]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
}

test "jsonpath bracket notation" {
    const allocator = std.testing.allocator;

    const input = "{\"first-name\":\"John\"}";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$['first-name']");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("John", result.values[0].str);
}

test "jsonpath union index" {
    const allocator = std.testing.allocator;

    const input = "[1, 2, 3, 4, 5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[0,2,4]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 3), result.values.len);
    try std.testing.expectEqualStrings("1", result.values[0].num.lexeme);
    try std.testing.expectEqualStrings("3", result.values[1].num.lexeme);
    try std.testing.expectEqualStrings("5", result.values[2].num.lexeme);
}

test "jsonpath union names" {
    const allocator = std.testing.allocator;

    const input = "{\"a\":1,\"b\":2,\"c\":3}";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$['a','c']");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 2), result.values.len);
    try std.testing.expectEqualStrings("1", result.values[0].num.lexeme);
    try std.testing.expectEqualStrings("3", result.values[1].num.lexeme);
}

test "jsonpath union negative index" {
    const allocator = std.testing.allocator;

    const input = "[1, 2, 3, 4, 5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[0,-1]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 2), result.values.len);
    try std.testing.expectEqualStrings("1", result.values[0].num.lexeme);
    try std.testing.expectEqualStrings("5", result.values[1].num.lexeme);
}

// ---------------------------------------------------------------------------
// Security / robustness regression tests (SEC-0011, SEC-0017, QUAL-0024/0028)
// ---------------------------------------------------------------------------

// Build a programmatically deeply-nested array Value: [[[...[]...]]] of `n` levels.
// Uses an arena so the entire tree is freed in one shot; bypasses the strict
// parser's depth cap so we can exercise the evaluator's own bound.
fn buildDeepArray(arena: std.mem.Allocator, depth: usize) !Value {
    var v: Value = .{ .arr = &.{} };
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        const items = try arena.alloc(Value, 1);
        items[0] = v;
        v = .{ .arr = items };
    }
    return v;
}

test "jsonpath recursive descent depth bound (SEC-0011)" {
    const allocator = std.testing.allocator;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Far deeper than max_query_depth; a recursive `$..x` must not overflow
    // the native stack — it must return a defined error instead.
    const deep = try buildDeepArray(arena.allocator(), 100_000);

    try std.testing.expectError(error.MaxDepthExceeded, query(allocator, deep, "$..foo"));
}

test "jsonpath nested wildcard query depth bound (SEC-0011)" {
    const allocator = std.testing.allocator;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const deep = try buildDeepArray(arena.allocator(), 100_000);

    // A recursive-descent wildcard (`$..[*]`) walks the whole instance tree;
    // it must also be bounded rather than overflowing the native stack.
    try std.testing.expectError(error.MaxDepthExceeded, query(allocator, deep, "$..[*]"));
}

test "jsonpath slice huge step does not panic (SEC-0017)" {
    const allocator = std.testing.allocator;

    const input = "[10,20,30,40,50]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // step == maxInt(i64); `i += step` would overflow i64. Must terminate.
    var result = try query(allocator, doc.root, "$[1::9223372036854775807]");
    defer result.deinit();

    // start=1, end=len, single element matched, then advance saturates/terminates.
    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("20", result.values[0].num.lexeme);
}

test "jsonpath negative index minInt does not panic (QUAL-0024)" {
    const allocator = std.testing.allocator;

    const input = "[1,2,3,4,5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // -minInt(i64) overflows on negation; out-of-range negative index → no match.
    var result = try query(allocator, doc.root, "$[-9223372036854775808]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.values.len);
}

test "jsonpath union negative index minInt does not panic (QUAL-0024)" {
    const allocator = std.testing.allocator;

    const input = "[1,2,3,4,5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // minInt in a union index list: skip it, keep the valid one.
    var result = try query(allocator, doc.root, "$[0,-9223372036854775808]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("1", result.values[0].num.lexeme);
}

test "jsonpath malformed filter does not match everything (QUAL-0028)" {
    const allocator = std.testing.allocator;

    const input =
        \\[{"x":1},{"x":2},{"x":3}]
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // A syntactically-broken filter must NOT match every element.
    try std.testing.expectError(error.SyntaxError, query(allocator, doc.root, "$[?(@.x ==)]"));
}

test "jsonpath unknown filter does not match everything (QUAL-0028)" {
    const allocator = std.testing.allocator;

    const input =
        \\[{"x":1},{"x":2},{"x":3}]
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // Garbage that is not even an @.field comparison must not pass all elements.
    try std.testing.expectError(error.SyntaxError, query(allocator, doc.root, "$[?(garbage)]"));
}

test "jsonpath negative slice step reverses (QUAL-0028)" {
    const allocator = std.testing.allocator;

    const input = "[0,1,2,3,4]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // `$[::-1]` must reverse (RFC 9535), never silently return empty.
    var result = try query(allocator, doc.root, "$[::-1]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 5), result.values.len);
    try std.testing.expectEqualStrings("4", result.values[0].num.lexeme);
    try std.testing.expectEqualStrings("3", result.values[1].num.lexeme);
    try std.testing.expectEqualStrings("2", result.values[2].num.lexeme);
    try std.testing.expectEqualStrings("1", result.values[3].num.lexeme);
    try std.testing.expectEqualStrings("0", result.values[4].num.lexeme);
}

test "jsonpath zero slice step errors (QUAL-0028)" {
    const allocator = std.testing.allocator;

    const input = "[0,1,2,3,4]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // `$[::0]` is an error, not an infinite loop or silent empty.
    try std.testing.expectError(error.SyntaxError, query(allocator, doc.root, "$[::0]"));
}
