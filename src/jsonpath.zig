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
//! - `[name1,name2,n]` - Union of names, indexes, slices and filters
//!
//! In names in quotes, a backslash escapes a quote or a backslash.

const std = @import("std");
const json = @import("json.zig");
const number_mod = @import("number.zig");
const value_mod = @import("value.zig");

const Value = json.Value;

/// JSONPath query error
pub const PathError = error{
    InvalidPath,
    SyntaxError,
    OutOfMemory,
    /// The query exceeded the per-query work budget (`max_visits`). Returned
    /// to defend against algorithmic-complexity DoS: recursive-descent (`..`)
    /// segments over a self-similar document can produce a combinatorial
    /// number of node visits / matches (e.g. C(D, N) for N `..name` segments
    /// over a tree of depth D) from a tiny, parser-legal input.
    QueryTooComplex,
};

/// Per-query node-visit budget. Every time the executor visits/enters a node
/// during traversal it increments a counter; once the counter exceeds this
/// cap the query aborts with `error.QueryTooComplex`. This bounds the total
/// work (and, transitively, the result set) for a single query regardless of
/// how the untrusted path interacts with the document shape.
///
/// The ceiling is deliberately generous so that real-world queries never hit
/// it; only pathological combinatorial traversals do. 1,000,000 node visits
/// is far beyond any legitimate query yet trips the combinatorial blowup
/// (e.g. C(30,10) = 30,045,015 matches) almost immediately.
const max_visits: usize = 1_000_000;

/// Members and selectors that a query may look at, for the same reason. Every 64
/// bytes or digits of what is compared count as one more.
const max_comparisons: usize = 10_000_000;

/// Segments of a path. Executing a path needs stack for each of them.
const max_segments = 256;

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
    // Everything the parsed path needs
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var parser: PathParser = .{ .arena = arena.allocator(), .path = path };
    const segments = try parser.parse();

    var executor: Executor = .{ .allocator = allocator };
    // On any error (including QueryTooComplex) free the partial results.
    // The Value entries are borrowed from `root` (not owned copies), so this
    // frees only the backing array; it never double-frees document data.
    errdefer executor.results.deinit(allocator);
    try executor.execute(root, segments);

    return .{
        .values = try executor.results.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Selects children of a node.
const Selector = union(enum) {
    name: []const u8, // .name or 'name'
    index: i64, // n
    wildcard, // *
    slice: Slice, // start:end:step
    /// ?(...); null if the expression is not supported. It then matches nothing.
    filter: ?Filter,
};

const Slice = struct {
    start: ?i64 = null,
    end: ?i64 = null,
    step: i64 = 1,
};

const Filter = struct {
    field: []const u8,
    op: Op,
    operand: union(enum) { str: []const u8, num: json.Number },

    const Op = enum { @"==", @"!=", @">=", @"<=", @">", @"<" };
};

/// `.name`, `[...]`, or one of them after `..`
const Segment = struct {
    /// Apply the selectors to all descendants too.
    descend: bool,
    selectors: []const Selector,
};

/// Parser for JSONPath expressions. Everything it allocates belongs to `arena`.
const PathParser = struct {
    arena: std.mem.Allocator,
    path: []const u8,
    pos: usize = 0,

    fn parse(self: *PathParser) PathError![]const Segment {
        var segments: std.ArrayList(Segment) = .empty;
        if (self.peek() == '$') self.pos += 1;
        while (self.pos < self.path.len) {
            if (segments.items.len == max_segments) return error.QueryTooComplex;
            try segments.append(self.arena, try self.parseSegment());
        }
        return segments.items;
    }

    fn peek(self: *const PathParser) ?u8 {
        return if (self.pos < self.path.len) self.path[self.pos] else null;
    }

    fn eat(self: *PathParser, c: u8) bool {
        if (self.peek() != c) return false;
        self.pos += 1;
        return true;
    }

    fn skipBlanks(self: *PathParser) void {
        while (self.peek() == ' ' or self.peek() == '\t') self.pos += 1;
    }

    fn parseSegment(self: *PathParser) PathError!Segment {
        const dot = self.eat('.');
        const descend = dot and self.eat('.');
        const selectors = if ((descend or !dot) and self.eat('['))
            try self.parseBracket()
        else blk: {
            const selector: Selector = if (dot and self.eat('*'))
                .wildcard
            else
                .{ .name = self.readIdentifier() };
            if (selector == .name and selector.name.len == 0) return error.SyntaxError;
            break :blk try self.arena.dupe(Selector, &.{selector});
        };
        return .{ .descend = descend, .selectors = selectors };
    }

    /// The selectors after `[`, up to and including `]`.
    fn parseBracket(self: *PathParser) PathError![]const Selector {
        var selectors: std.ArrayList(Selector) = .empty;
        var bare_name = false;
        while (true) {
            self.skipBlanks();
            const quoted = self.peek() == '\'' or self.peek() == '"';
            const selector = try self.parseSelector();
            if (selector == .name and !quoted) bare_name = true;
            try selectors.append(self.arena, selector);
            self.skipBlanks();
            if (self.eat(']')) break;
            if (!self.eat(',')) return error.SyntaxError;
        }
        // Names without quotes are only accepted in a list.
        if (bare_name and selectors.items.len == 1) return error.SyntaxError;
        return selectors.items;
    }

    fn parseSelector(self: *PathParser) PathError!Selector {
        const c = self.peek() orelse return error.SyntaxError;
        if (self.eat('*')) return .wildcard;
        if (self.eat('?')) return .{ .filter = try self.parseFilter() };
        if (c == '\'' or c == '"') return .{ .name = try self.parseQuoted() };

        const start = self.pos;
        while (self.peek()) |ch| : (self.pos += 1) {
            if (ch == ',' or ch == ']') break;
        }
        const text = std.mem.trim(u8, self.path[start..self.pos], " \t");
        if (std.mem.indexOfScalar(u8, text, ':') != null) return .{ .slice = try parseSlice(text) };
        if (std.fmt.parseInt(i64, text, 10)) |index| return .{ .index = index } else |_| {}
        if (text.len == 0) return error.SyntaxError;
        for (text) |ch| if (!isNameChar(ch)) return error.SyntaxError;
        return .{ .name = text };
    }

    /// A name in quotes. A backslash escapes a quote or a backslash, and stands
    /// for itself before anything else.
    fn parseQuoted(self: *PathParser) PathError![]const u8 {
        const quote = self.path[self.pos];
        self.pos += 1;
        const start = self.pos;
        var name: std.ArrayList(u8) = .empty;
        var copied = start;
        while (self.peek()) |c| : (self.pos += 1) {
            if (c == quote) {
                defer self.pos += 1;
                if (copied == start) return self.path[start..self.pos];
                try name.appendSlice(self.arena, self.path[copied..self.pos]);
                return name.items;
            }
            if (c == '\\' and self.pos + 1 < self.path.len) {
                const next = self.path[self.pos + 1];
                if (next == '\'' or next == '"' or next == '\\') {
                    try name.appendSlice(self.arena, self.path[copied..self.pos]);
                    self.pos += 1;
                    copied = self.pos;
                }
            }
        }
        return error.SyntaxError;
    }

    fn parseSlice(text: []const u8) PathError!Slice {
        var slice: Slice = .{};
        var parts = std.mem.splitScalar(u8, text, ':');
        var i: usize = 0;
        while (parts.next()) |part| : (i += 1) {
            const trimmed = std.mem.trim(u8, part, " \t");
            const value: ?i64 = if (trimmed.len == 0)
                null
            else
                std.fmt.parseInt(i64, trimmed, 10) catch return error.SyntaxError;
            switch (i) {
                0 => slice.start = value,
                1 => slice.end = value,
                2 => slice.step = value orelse 1,
                else => return error.SyntaxError,
            }
        }
        return slice;
    }

    /// The expression after `?`, in parentheses.
    fn parseFilter(self: *PathParser) PathError!?Filter {
        if (!self.eat('(')) return error.SyntaxError;
        const start = self.pos;
        var depth: usize = 1;
        var quote: ?u8 = null;
        while (self.peek()) |c| {
            self.pos += 1;
            if (quote) |q| {
                if (c == q) quote = null;
            } else switch (c) {
                '\'', '"' => quote = c,
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return self.parseComparison(self.path[start .. self.pos - 1]);
                },
                else => {},
            }
        }
        return error.SyntaxError;
    }

    /// `@.field op value`, with a string or a number as value.
    ///
    /// Fail closed (GAP-005): anything else, including function extensions like
    /// length(), gives null, which must not match every item.
    fn parseComparison(self: *PathParser, expr: []const u8) PathError!?Filter {
        var rest = std.mem.trim(u8, expr, " ");
        if (!std.mem.startsWith(u8, rest, "@.")) return null;
        rest = rest[2..];

        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
        const field = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], " ");

        const op: Filter.Op = inline for (@typeInfo(Filter.Op).@"enum".fields) |f| {
            if (std.mem.startsWith(u8, rest, f.name)) {
                rest = std.mem.trimStart(u8, rest[f.name.len..], " ");
                break @enumFromInt(f.value);
            }
        } else return null;

        if (rest.len >= 2 and (rest[0] == '\'' or rest[0] == '"')) {
            if (rest[rest.len - 1] != rest[0]) return null;
            return .{ .field = field, .op = op, .operand = .{ .str = rest[1 .. rest.len - 1] } };
        }
        if (!value_mod.isNumberLexeme(rest)) return null;
        return .{ .field = field, .op = op, .operand = .{ .num = try number_mod.parseNumber(rest, self.arena) } };
    }

    fn isNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
    }

    fn readIdentifier(self: *PathParser) []const u8 {
        const start = self.pos;
        while (self.pos < self.path.len and isNameChar(self.path[self.pos])) self.pos += 1;
        return self.path[start..self.pos];
    }
};

/// Applies the parsed segments to a document.
const Executor = struct {
    allocator: std.mem.Allocator,
    results: std.ArrayList(Value) = .empty,
    /// Budgets guarding against combinatorial blowup.
    visits: usize = 0,
    comparisons: usize = 0,

    const Error = error{ OutOfMemory, QueryTooComplex };

    fn visit(self: *Executor) Error!void {
        self.visits += 1;
        if (self.visits > max_visits) return error.QueryTooComplex;
    }

    fn compare(self: *Executor, count: usize) Error!void {
        self.comparisons +|= count;
        if (self.comparisons > max_comparisons) return error.QueryTooComplex;
    }

    fn equal(self: *Executor, a: []const u8, b: []const u8) Error!bool {
        if (a.len != b.len) return false;
        try self.compare(a.len / 64);
        return std.mem.eql(u8, a, b);
    }

    fn execute(self: *Executor, current: Value, segments: []const Segment) Error!void {
        try self.visit();
        if (segments.len == 0) return self.results.append(self.allocator, current);
        if (segments[0].descend) return self.descend(current, segments);
        return self.selectAll(current, segments);
    }

    /// The first segment for `current`, then for all its descendants.
    fn descend(self: *Executor, current: Value, segments: []const Segment) Error!void {
        try self.visit();
        try self.selectAll(current, segments);
        switch (current) {
            .obj => |obj| for (obj) |m| try self.descend(m.v, segments),
            .arr => |arr| for (arr) |item| try self.descend(item, segments),
            else => {},
        }
    }

    fn selectAll(self: *Executor, current: Value, segments: []const Segment) Error!void {
        try self.compare(segments[0].selectors.len);
        for (segments[0].selectors) |selector| try self.select(current, selector, segments[1..]);
    }

    fn select(self: *Executor, current: Value, selector: Selector, rest: []const Segment) Error!void {
        switch (selector) {
            .name => |name| if (current == .obj) {
                try self.compare(current.obj.len);
                for (current.obj) |m| {
                    if (try self.equal(m.k, name)) try self.execute(m.v, rest);
                }
            },
            .wildcard => switch (current) {
                .obj => |obj| for (obj) |m| try self.execute(m.v, rest),
                .arr => |arr| for (arr) |item| try self.execute(item, rest),
                else => {},
            },
            .index => |index| if (current == .arr) {
                const len: i64 = @intCast(current.arr.len);
                const i = if (index < 0) len + index else index;
                if (i >= 0 and i < len) try self.execute(current.arr[@intCast(i)], rest);
            },
            .slice => |slice| if (current == .arr) try self.selectSlice(current.arr, slice, rest),
            .filter => |filter| if (current == .arr) {
                const f = filter orelse return;
                for (current.arr) |item| {
                    if (try self.matches(item, f)) try self.execute(item, rest);
                }
            },
        }
    }

    fn selectSlice(self: *Executor, arr: []const Value, slice: Slice, rest: []const Segment) Error!void {
        const len: i64 = @intCast(arr.len);
        const step = slice.step;
        if (step > 0) {
            var i = std.math.clamp(fromEnd(slice.start orelse 0, len), 0, len);
            const end = std.math.clamp(fromEnd(slice.end orelse len, len), 0, len);
            while (i < end) : (i +|= step) try self.execute(arr[@intCast(i)], rest);
        } else if (step < 0) {
            var i = std.math.clamp(fromEnd(slice.start orelse len - 1, len), -1, len - 1);
            const end = if (slice.end) |end| std.math.clamp(fromEnd(end, len), -1, len - 1) else -1;
            while (i > end) : (i +|= step) try self.execute(arr[@intCast(i)], rest);
        }
    }

    fn fromEnd(index: i64, len: i64) i64 {
        return if (index < 0) len + index else index;
    }

    fn matches(self: *Executor, item: Value, filter: Filter) Error!bool {
        if (item != .obj) return false;
        try self.compare(item.obj.len);
        const field = for (item.obj) |m| {
            if (try self.equal(m.k, filter.field)) break m.v;
        } else return false;

        switch (filter.operand) {
            .str => |str| {
                if (field != .str) return false;
                return switch (filter.op) {
                    .@"==" => try self.equal(field.str, str),
                    .@"!=" => !try self.equal(field.str, str),
                    else => false,
                };
            },
            .num => |num| {
                if (field != .num) return false;
                try self.compare((field.num.digits.len + num.digits.len) / 64);
                const order = number_mod.compare(field.num, num);
                return switch (filter.op) {
                    .@"==" => order == 0,
                    .@"!=" => order != 0,
                    .@">=" => order >= 0,
                    .@"<=" => order <= 0,
                    .@">" => order > 0,
                    .@"<" => order < 0,
                };
            },
        }
    }
};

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

// ASR-007: negating an attacker-controlled i64 index parsed from the path
// overflows when idx == std.math.minInt(i64) (since -minInt(i64) is not
// representable), which previously panicked. Such an index is always out of
// range for any real array, so it must be treated as "no match" instead of
// aborting.

test "jsonpath single index i64 min no crash" {
    const allocator = std.testing.allocator;

    const input = "[1, 2, 3, 4, 5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // Single-index path uses addition and is already safe, but assert it too.
    var result = try query(allocator, doc.root, "$[-9223372036854775808]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.values.len);
}

test "jsonpath union index i64 min no crash" {
    const allocator = std.testing.allocator;

    const input = "[1, 2, 3, 4, 5]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    // The union form previously panicked on -idx overflow for i64 min.
    var result = try query(allocator, doc.root, "$[-9223372036854775808,0]");
    defer result.deinit();

    // The out-of-range min index yields no match; index 0 still matches.
    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("1", result.values[0].num.lexeme);
}

test "jsonpath normal negative index still works" {
    const allocator = std.testing.allocator;

    const input = "[1, 2, 3]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[-1]");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.values.len);
    try std.testing.expectEqualStrings("3", result.values[0].num.lexeme);
}

// GAP-005: an unrecognized filter function (e.g. length()/count()/match())
// must fail closed (no match) rather than silently passing every item, which
// would be a validation-bypass-style surprise.
test "jsonpath unknown filter function fails closed" {
    const allocator = std.testing.allocator;

    const input =
        \\[{"name":"Alice"},{"name":"Bob"}]
    ;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, input, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$[?(length(@.name) > 5)]");
    defer result.deinit();

    // Unsupported function predicate => no items match (fail closed).
    try std.testing.expectEqual(@as(usize, 0), result.values.len);
}

// NEW-003: recursive-descent (`..`) over a self-similar document is
// combinatorial. With N `..a` segments over a tree of depth D the number of
// matches is C(D, N), so a tiny path can force tens of millions of node
// visits and matches from a small, parser-legal input. The per-query
// node-visit budget (`max_visits`) must trip and return
// `error.QueryTooComplex` quickly instead of grinding for seconds.
//
// Build a self-similar object `{"a": {"a": {"a": ... }}}` of the given depth.
fn buildSelfSimilar(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, depth: usize) !void {
    if (depth == 0) {
        try buf.appendSlice(allocator, "1");
        return;
    }
    try buf.appendSlice(allocator, "{\"a\":");
    try buildSelfSimilar(buf, allocator, depth - 1);
    try buf.appendSlice(allocator, "}");
}

test "jsonpath recursive descent budget trips on combinatorial blowup" {
    const allocator = std.testing.allocator;

    // Depth 30 with 10 `..a` segments would (without a budget) produce
    // C(30,10) = 30,045,015 matches and many seconds of CPU. Keep the input
    // tiny; the budget should trip almost immediately.
    var doc_buf: std.ArrayList(u8) = .empty;
    defer doc_buf.deinit(allocator);
    try buildSelfSimilar(&doc_buf, allocator, 30);

    var err = json.ParseError.init();
    var doc = try json.parse(allocator, doc_buf.items, .{}, &err);
    defer doc.deinit();

    // 10 `..a` segments: "$..a..a..a..a..a..a..a..a..a..a".
    const path = "$..a..a..a..a..a..a..a..a..a..a";

    try std.testing.expectError(error.QueryTooComplex, query(allocator, doc.root, path));
}

test "jsonpath recursive descent within budget still works" {
    // POSITIVE control: a small `$..a..a` over the same self-similar shape
    // stays well under the budget and returns the correct match count. With
    // depth D and N `..a` segments the count is C(D, N); for D=5, N=2 that is
    // C(5,2) = 10.
    const allocator = std.testing.allocator;

    var doc_buf: std.ArrayList(u8) = .empty;
    defer doc_buf.deinit(allocator);
    try buildSelfSimilar(&doc_buf, allocator, 5);

    var err = json.ParseError.init();
    var doc = try json.parse(allocator, doc_buf.items, .{}, &err);
    defer doc.deinit();

    var result = try query(allocator, doc.root, "$..a..a");
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 10), result.values.len);
}

test "jsonpath ordinary queries stay well under budget" {
    // POSITIVE controls: common queries must keep returning correct results.
    const allocator = std.testing.allocator;

    {
        const input =
            \\{"a":{"b":42}}
        ;
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, input, .{}, &err);
        defer doc.deinit();

        var result = try query(allocator, doc.root, "$.a.b");
        defer result.deinit();

        try std.testing.expectEqual(@as(usize, 1), result.values.len);
        try std.testing.expectEqualStrings("42", result.values[0].num.lexeme);
    }

    {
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

    {
        const input = "[10,20,30]";
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, input, .{}, &err);
        defer doc.deinit();

        var result = try query(allocator, doc.root, "$[*]");
        defer result.deinit();

        try std.testing.expectEqual(@as(usize, 3), result.values.len);
    }

    {
        const input = "{\"a\":1,\"b\":2,\"c\":3}";
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, input, .{}, &err);
        defer doc.deinit();

        var result = try query(allocator, doc.root, "$.*");
        defer result.deinit();

        try std.testing.expectEqual(@as(usize, 3), result.values.len);
    }
}

fn expectQuery(document: []const u8, path: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("{s} on {s}\n", .{ path, document });
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, document, .{}, &err);
    defer doc.deinit();
    var result = try query(allocator, doc.root, path);
    defer result.deinit();
    const text = try json.stringify(allocator, .{ .arr = @constCast(result.values) });
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectQueryError(expected: PathError, document: []const u8, path: []const u8) !void {
    errdefer std.debug.print("{s} on {s}\n", .{ path[0..@min(path.len, 80)], document[0..@min(document.len, 80)] });
    try std.testing.expectError(expected, expectQuery(document, path, ""));
}

test "path length and root position are limited" {
    const long = try std.testing.allocator.alloc(u8, 1 + 2 * 1_000_000);
    defer std.testing.allocator.free(long);
    long[0] = '$';
    for (long[1..], 0..) |*c, i| c.* = if (i % 2 == 0) '.' else 'a';
    try expectQueryError(error.QueryTooComplex, "{\"a\":1}", long);
    try expectQueryError(error.SyntaxError, "{\"a\":1}", "$.a$.a");
    try expectQuery("{\"a\":{\"a\":1}}", "$.a.a", "[1]");
}

test "lists of selectors use little memory and are charged" {
    const allocator = std.testing.allocator;
    const n = 2000;
    const document = "[" ++ "0," ** (n - 1) ++ "0]";
    const path = "$[*][" ++ "0," ** (n - 1) ++ "0]";
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, document, .{}, &err);
    defer doc.deinit();
    const memory = try allocator.alloc(u8, 4 << 20);
    defer allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const result = try query(fixed.allocator(), doc.root, path);
    try std.testing.expectEqual(@as(usize, 0), result.values.len);

    // 5000 * 5000 comparisons
    const long = "[" ++ "0," ** 4999 ++ "0]";
    try expectQueryError(error.QueryTooComplex, long, "$[*][" ++ "0," ** 4999 ++ "0]");
}

test "slices with extreme and negative steps" {
    const doc = "[0,1,2,3,4]";
    try expectQuery(doc, "$[1::9223372036854775807]", "[1]");
    try expectQuery(doc, "$[-9223372036854775808:9223372036854775807:2]", "[0,2,4]");
    try expectQuery(doc, "$[::-1]", "[4,3,2,1,0]");
    try expectQuery(doc, "$[3:0:-2]", "[3,1]");
    try expectQuery(doc, "$[-2::-9223372036854775808]", "[3]");
    try expectQuery(doc, "$[1:-9:-1]", "[1,0]");
    try expectQuery(doc, "$[9223372036854775807:-9223372036854775808:-4]", "[4,0]");
    try expectQuery(doc, "$[::0]", "[]");
    try expectQuery("[]", "$[::-1]", "[]");
}

test "every selector works after two dots" {
    const doc = "{\"a\":[1,[2,3]],\"b\":{\"a\":4}}";
    try expectQuery(doc, "$..a", "[[1,[2,3]],4]");
    try expectQuery(doc, "$..[0]", "[1,2]");
    try expectQuery(doc, "$..[-1:]", "[[2,3],3]");
    try expectQuery(doc, "$..['a',0]", "[[1,[2,3]],1,2,4]");
    try expectQuery("[[0]]", "$..*", "[[0],0]");
    try expectQuery("{\"x\":[{\"n\":1},{\"n\":2}]}", "$..[?(@.n>1)]", "[{\"n\":2}]");
}

test "syntax errors do not depend on the document" {
    for ([_][]const u8{ "$..", "$.x[", "$.x[1", "$.x[]", "$.x[1:2:3:4]", "$.x['a]", "$.x.", "$x$", "$[?(@.a==1)", "$[a]", "$[1,]", "$...a" }) |path| {
        try expectQueryError(error.SyntaxError, "[]", path);
    }
}

test "names can contain commas, quotes and brackets" {
    const doc = "{\"a,b\":1,\"it's\":2,\"]\":3,\"\\\\\":4,\"a\\\\b\":5}";
    try expectQuery(doc, "$['a,b','it\\'s']", "[1,2]");
    try expectQuery(doc, "$[\"it's\"]", "[2]");
    try expectQuery(doc, "$[']','\\\\']", "[3,4]");
    try expectQuery(doc, "$['a\\b']", "[5]");
}

test "filters compare numbers exactly" {
    const doc = "[{\"n\":9007199254740993},{\"n\":1e400},{\"n\":0.1}]";
    try expectQuery(doc, "$[?(@.n == 9007199254740992)]", "[]");
    try expectQuery(doc, "$[?(@.n == 9007199254740993)]", "[{\"n\":9007199254740993}]");
    try expectQuery(doc, "$[?(@.n > 1e399)]", "[{\"n\":1e400}]");
    try expectQuery(doc, "$[?(@.n <= 0.10)]", "[{\"n\":0.1}]");
    try expectQuery(doc, "$[?(@.n > -inf)]", "[]");
    try expectQuery("[{\"s\":\")\"}]", "$[?(@.s == ')')]", "[{\"s\":\")\"}]");
}

test "SONNY-8483: the length of what is compared counts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, 1 << 20);
    @memset(text, '1');
    const member = [_]json.Member{.{ .k = "a", .v = .{ .str = text } }};
    const named = [_]json.Member{.{ .k = text, .v = .null }};
    const number = [_]json.Member{.{ .k = "a", .v = .{ .num = .{ .lexeme = text, .sign = 1, .digits = text, .exp10 = 0 } } }};
    for ([_]struct { []const json.Member, []const u8 }{
        .{ &member, try std.fmt.allocPrint(a, "$[?(@.a=='{s}')]", .{text}) },
        .{ &number, try std.fmt.allocPrint(a, "$[?(@.a=={s})]", .{text}) },
        .{ &named, try std.fmt.allocPrint(a, "$[*]['{s}']", .{text}) },
    }) |case| {
        const items = try a.alloc(Value, 2_000);
        @memset(items, .{ .obj = @constCast(case[0]) });
        try std.testing.expectError(error.QueryTooComplex, query(a, .{ .arr = items }, case[1]));
        try std.testing.expectEqual(10, (try query(a, .{ .arr = items[0..10] }, case[1])).values.len);
    }
}
