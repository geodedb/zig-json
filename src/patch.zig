// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! RFC 6902 JSON Patch
//!
//! Implements JSON Patch operations for modifying JSON documents:
//! - add: Add a value at the target location
//! - remove: Remove the value at the target location
//! - replace: Replace the value at the target location
//! - move: Move a value from one location to another
//! - copy: Copy a value from one location to another
//! - test: Test that a value at the target location equals a specified value

const std = @import("std");
const json = @import("json.zig");
const pointer_mod = @import("pointer.zig");
const number_mod = @import("number.zig");
const value_mod = @import("value.zig");

const Value = json.Value;
const Member = json.Member;

/// Patch operation types
pub const OpType = enum {
    add,
    remove,
    replace,
    move,
    copy,
    @"test",
};

/// A single patch operation
pub const Operation = struct {
    op: OpType,
    path: []const u8,
    value: ?Value = null, // Required for add, replace, test
    from: ?[]const u8 = null, // Required for move, copy
};

/// Error types for patch operations
pub const PatchError = error{
    InvalidPatch,
    InvalidPath,
    PathNotFound,
    TestFailed,
    OutOfMemory,
    /// The operations exceed one of the limits in `ApplyOptions`.
    LimitExceeded,
};

/// Limits for all operations of a patch together. The document itself does not
/// count, whatever its size.
pub const ApplyOptions = struct {
    /// Bytes of keys, strings and numbers that `add`, `replace` and `copy` add
    max_bytes: usize = 8 * 1024 * 1024,
    /// Values that `add`, `replace` and `copy` add
    max_nodes: u32 = 1_000_000,
    /// Depth of the values that operations put into the document
    max_depth: u16 = 256,
    /// Work: about the values and members that are looked at, moved or copied
    max_steps: u64 = 1_000_000_000,
};

/// Apply a JSON Patch document to a value
/// Returns a new modified document (does not modify original)
pub fn apply(allocator: std.mem.Allocator, doc: Value, patch: []const Operation) PatchError!Value {
    return applyWithOptions(allocator, doc, patch, .{});
}

/// `apply` with other limits
pub fn applyWithOptions(allocator: std.mem.Allocator, doc: Value, patch: []const Operation, options: ApplyOptions) PatchError!Value {
    var patcher: Patcher = .{ .allocator = allocator, .root = try value_mod.clone(allocator, doc), .options = options };
    errdefer freeValue(allocator, patcher.root);
    for (patch) |op| try patcher.applyOperation(op);
    return patcher.root;
}

/// Changes a document in place. `root` is complete after every error, and can
/// be freed.
const Patcher = struct {
    allocator: std.mem.Allocator,
    root: Value,
    options: ApplyOptions,
    added_bytes: usize = 0,
    added_nodes: usize = 0,
    steps: u64 = 0,

    /// The last reference token of a path and what it refers to a child of.
    const Location = struct {
        parent: *Value,
        token: []const u8,
    };

    fn applyOperation(self: *Patcher, op: Operation) PatchError!void {
        switch (op.op) {
            .add => try self.addCopy(op.path, op.value orelse return error.InvalidPatch),
            .remove => {
                const removed = try self.take(op.path);
                freeValue(self.allocator, removed);
            },
            .replace => {
                const value = op.value orelse return error.InvalidPatch;
                const target = try self.find(op.path);
                const in_array = op.path.len > 0 and (try self.locate(op.path)).parent.* == .arr;
                if (!in_array) return self.addCopy(op.path, value);
                try self.charge(value, op.path);
                const copy = try value_mod.clone(self.allocator, value);
                freeValue(self.allocator, target.*);
                target.* = copy;
            },
            .move => {
                const from = op.from orelse return error.InvalidPatch;
                if (std.mem.eql(u8, from, op.path)) {
                    _ = try self.find(from);
                    return;
                }
                const moved = try self.take(from);
                errdefer freeValue(self.allocator, moved);
                _ = try self.measure(moved, op.path);
                try self.put(op.path, moved);
            },
            .copy => {
                const from = op.from orelse return error.InvalidPatch;
                const source = try self.find(from);
                try self.addCopy(op.path, source.*);
            },
            .@"test" => {
                const expected = op.value orelse return error.InvalidPatch;
                const actual = try self.find(op.path);
                if (!try self.equal(actual.*, expected)) return error.TestFailed;
            },
        }
    }

    fn step(self: *Patcher, count: usize) error{LimitExceeded}!void {
        self.steps +|= count;
        if (self.steps > self.options.max_steps) return error.LimitExceeded;
    }

    const Size = struct { nodes: usize = 0, bytes: usize = 0 };

    /// The size of `value`, which must not be too deep for `path`.
    fn measure(self: *Patcher, value: Value, path: []const u8) error{LimitExceeded}!Size {
        var size: Size = .{};
        try self.measureInto(&size, value, 1 + std.mem.count(u8, path, "/"));
        return size;
    }

    fn measureInto(self: *Patcher, size: *Size, value: Value, depth: usize) error{LimitExceeded}!void {
        try self.step(1);
        size.nodes += 1;
        switch (value) {
            .null, .bool => {},
            .num => |n| size.bytes += n.lexeme.len + n.digits.len,
            .str => |s| size.bytes += s.len,
            .arr => |arr| {
                if (depth > self.options.max_depth) return error.LimitExceeded;
                for (arr) |item| try self.measureInto(size, item, depth + 1);
            },
            .obj => |obj| {
                if (depth > self.options.max_depth) return error.LimitExceeded;
                for (obj) |m| {
                    size.bytes += m.k.len;
                    try self.measureInto(size, m.v, depth + 1);
                }
            },
        }
    }

    /// Count a copy of `value` that is added at `path`.
    fn charge(self: *Patcher, value: Value, path: []const u8) error{LimitExceeded}!void {
        const size = try self.measure(value, path);
        self.added_nodes += size.nodes;
        self.added_bytes += size.bytes;
        if (self.added_nodes > self.options.max_nodes) return error.LimitExceeded;
        if (self.added_bytes > self.options.max_bytes) return error.LimitExceeded;
    }

    fn addCopy(self: *Patcher, path: []const u8, value: Value) PatchError!void {
        try self.charge(value, path);
        const copy = try value_mod.clone(self.allocator, value);
        errdefer freeValue(self.allocator, copy);
        try self.put(path, copy);
    }

    /// The value at a path
    fn find(self: *Patcher, path: []const u8) PatchError!*Value {
        if (path.len == 0) return &self.root;
        const location = try self.locate(path);
        return self.child(location);
    }

    fn locate(self: *Patcher, path: []const u8) PatchError!Location {
        if (path.len == 0 or path[0] != '/') return error.InvalidPath;
        var parent = &self.root;
        var tokens = std.mem.splitScalar(u8, path[1..], '/');
        var token = tokens.first();
        while (tokens.next()) |next| : (token = next) {
            parent = try self.child(.{ .parent = parent, .token = token });
        }
        return .{ .parent = parent, .token = token };
    }

    fn child(self: *Patcher, location: Location) PatchError!*Value {
        switch (location.parent.*) {
            .obj => |obj| {
                const i = try self.findMember(obj, location.token, 0) orelse return error.PathNotFound;
                return &obj[i].v;
            },
            .arr => |arr| {
                const i = pointer_mod.parseIndex(location.token) orelse return error.InvalidPath;
                if (i >= arr.len) return error.PathNotFound;
                return &arr[i];
            },
            else => return error.PathNotFound,
        }
    }

    /// The first member from `start` on that a reference token names
    fn findMember(self: *Patcher, obj: []const Member, token: []const u8, start: usize) PatchError!?usize {
        for (obj[start..], start..) |m, i| {
            // Names of other lengths differ at once; an escape makes them shorter.
            try self.step(if (m.k.len <= token.len) 1 + m.k.len / 16 else 1);
            if (pointer_mod.tokenEqualsKey(token, m.k) catch return error.InvalidPath) return i;
        }
        return null;
    }

    /// Add `value`, or replace a member with it. It belongs to the document
    /// unless there is an error.
    fn put(self: *Patcher, path: []const u8, value: Value) PatchError!void {
        if (path.len == 0) {
            freeValue(self.allocator, self.root);
            self.root = value;
            return;
        }
        const location = try self.locate(path);
        const token = location.token;
        switch (location.parent.*) {
            .obj => |obj| if (try self.findMember(obj, token, 0)) |i| {
                try self.removeMembers(location, i + 1);
                const member = &location.parent.obj[i];
                freeValue(self.allocator, member.v);
                member.v = value;
            } else {
                const key = pointer_mod.unescape(token, self.allocator) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidPointer => return error.InvalidPath,
                };
                errdefer self.allocator.free(key);
                self.added_bytes += key.len;
                if (self.added_bytes > self.options.max_bytes) return error.LimitExceeded;
                try self.step(obj.len / 8);
                const members = try self.allocator.realloc(obj, obj.len + 1);
                members[obj.len] = .{ .k = key, .v = value };
                location.parent.* = .{ .obj = members };
            },
            .arr => |arr| {
                const i = if (std.mem.eql(u8, token, "-"))
                    arr.len
                else
                    pointer_mod.parseIndex(token) orelse return error.InvalidPath;
                if (i > arr.len) return error.PathNotFound;
                try self.step(arr.len / 8 + (arr.len - i));
                const items = try self.allocator.realloc(arr, arr.len + 1);
                @memmove(items[i + 1 ..], items[i..arr.len]);
                items[i] = value;
                location.parent.* = .{ .arr = items };
            },
            else => return error.PathNotFound,
        }
    }

    /// Remove the value at a path and return it.
    fn take(self: *Patcher, path: []const u8) PatchError!Value {
        const location = try self.locate(path);
        switch (location.parent.*) {
            .obj => |obj| {
                const first = try self.findMember(obj, location.token, 0) orelse return error.PathNotFound;
                const value = obj[first].v;
                obj[first].v = .null;
                errdefer freeValue(self.allocator, value);
                try self.removeMembers(location, first);
                return value;
            },
            .arr => |arr| {
                const i = pointer_mod.parseIndex(location.token) orelse return error.InvalidPath;
                if (i >= arr.len) return error.PathNotFound;
                try self.step(arr.len / 8 + (arr.len - i));
                const value = arr[i];
                @memmove(arr[i .. arr.len - 1], arr[i + 1 ..]);
                arr[arr.len - 1] = .null;
                errdefer freeValue(self.allocator, value);
                location.parent.* = .{ .arr = try self.allocator.realloc(arr, arr.len - 1) };
                return value;
            },
            else => return error.PathNotFound,
        }
    }

    /// Remove all members with the name of the location from `start` on.
    /// There is more than one if the parser allowed it.
    fn removeMembers(self: *Patcher, location: Location, start: usize) PatchError!void {
        const obj = location.parent.obj;
        var count: usize = 0;
        var next = start;
        while (try self.findMember(obj, location.token, next)) |i| : (next = i + 1) count += 1;
        if (count == 0) return;

        try self.step(obj.len / 8);
        const members = try self.allocator.alloc(Member, obj.len - count);
        var kept: usize = 0;
        for (obj, 0..) |m, i| {
            if (i >= start and (pointer_mod.tokenEqualsKey(location.token, m.k) catch false)) {
                value_mod.freeMember(self.allocator, m);
            } else {
                members[kept] = m;
                kept += 1;
            }
        }
        self.allocator.free(obj);
        location.parent.* = .{ .obj = members };
    }

    fn equal(self: *Patcher, a: Value, b: Value) error{LimitExceeded}!bool {
        try self.step(1);
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        switch (a) {
            .null => return true,
            .bool => |v| return v == b.bool,
            .num => |n| {
                try self.step(@min(n.digits.len, b.num.digits.len) / 16);
                return number_mod.compare(n, b.num) == 0;
            },
            .str => |s| {
                try self.step(s.len / 16);
                return std.mem.eql(u8, s, b.str);
            },
            .arr => |arr| {
                if (arr.len != b.arr.len) return false;
                for (arr, b.arr) |x, y| if (!try self.equal(x, y)) return false;
                return true;
            },
            .obj => |obj| {
                if (obj.len != b.obj.len) return false;
                for (obj, 0..) |m, i| {
                    const other = try self.findKey(b.obj, m.k, i) orelse return false;
                    if (!try self.equal(m.v, other)) return false;
                }
                return true;
            },
        }
    }

    /// The value of the member `key`, which is likely at `guess`
    fn findKey(self: *Patcher, obj: []const Member, key: []const u8, guess: usize) error{LimitExceeded}!?Value {
        for (0..obj.len) |i| {
            const m = obj[(guess + i) % obj.len];
            try self.step(if (m.k.len == key.len) 1 + key.len / 16 else 1);
            if (std.mem.eql(u8, m.k, key)) return m.v;
        }
        return null;
    }
};

/// Free a value returned by a function of this module
pub const freeValue = value_mod.free;

/// Parse a patch document from JSON
pub fn parsePatch(allocator: std.mem.Allocator, patch_doc: Value) PatchError![]Operation {
    if (patch_doc != .arr) return error.InvalidPatch;

    var ops: std.ArrayList(Operation) = .empty;
    errdefer ops.deinit(allocator);

    for (patch_doc.arr) |op_value| {
        if (op_value != .obj) return error.InvalidPatch;

        var op_type: ?OpType = null;
        var path: ?[]const u8 = null;
        var value: ?Value = null;
        var from: ?[]const u8 = null;

        for (op_value.obj) |m| {
            if (std.mem.eql(u8, m.k, "op")) {
                if (m.v != .str) return error.InvalidPatch;
                if (std.mem.eql(u8, m.v.str, "add")) op_type = .add else if (std.mem.eql(u8, m.v.str, "remove")) op_type = .remove else if (std.mem.eql(u8, m.v.str, "replace")) op_type = .replace else if (std.mem.eql(u8, m.v.str, "move")) op_type = .move else if (std.mem.eql(u8, m.v.str, "copy")) op_type = .copy else if (std.mem.eql(u8, m.v.str, "test")) op_type = .@"test" else return error.InvalidPatch;
            } else if (std.mem.eql(u8, m.k, "path")) {
                if (m.v != .str) return error.InvalidPatch;
                path = m.v.str;
            } else if (std.mem.eql(u8, m.k, "value")) {
                value = m.v;
            } else if (std.mem.eql(u8, m.k, "from")) {
                if (m.v != .str) return error.InvalidPatch;
                from = m.v.str;
            }
        }

        if (op_type == null or path == null) return error.InvalidPatch;

        try ops.append(allocator, .{
            .op = op_type.?,
            .path = path.?,
            .value = value,
            .from = from,
        });
    }

    return ops.toOwnedSlice(allocator);
}

// ============================================================================
// JSON Diff (RFC 6902 Patch Generation)
// ============================================================================

/// Generate a JSON Patch document that transforms 'from' into 'to'
/// Caller must free the returned operations and their string allocations
pub fn diff(allocator: std.mem.Allocator, from: Value, to: Value) PatchError![]Operation {
    var ops: std.ArrayList(Operation) = .empty;
    errdefer {
        for (ops.items) |op| freeOperation(allocator, op);
        ops.deinit(allocator);
    }

    try diffValues(allocator, &ops, "", from, to);

    return ops.toOwnedSlice(allocator);
}

/// Free operations returned by diff
pub fn freeDiffOperations(allocator: std.mem.Allocator, ops: []Operation) void {
    for (ops) |op| {
        freeOperation(allocator, op);
    }
    allocator.free(ops);
}

fn freeOperation(allocator: std.mem.Allocator, op: Operation) void {
    allocator.free(op.path);
    if (op.from) |from| allocator.free(from);
    if (op.value) |val| freeValue(allocator, val);
}

fn diffValues(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), path: []const u8, from: Value, to: Value) PatchError!void {
    // If types differ or both are primitives, check for difference
    if (@intFromEnum(from) != @intFromEnum(to)) {
        try ops.append(allocator, .{
            .op = .replace,
            .path = try allocator.dupe(u8, path),
            .value = try value_mod.clone(allocator, to),
        });
        return;
    }

    switch (from) {
        .null => {
            // Both are null, no change
        },
        .bool => |b| {
            if (b != to.bool) {
                try ops.append(allocator, .{
                    .op = .replace,
                    .path = try allocator.dupe(u8, path),
                    .value = .{ .bool = to.bool },
                });
            }
        },
        .num => {
            if (!valuesEqual(from, to)) {
                try ops.append(allocator, .{
                    .op = .replace,
                    .path = try allocator.dupe(u8, path),
                    .value = try value_mod.clone(allocator, to),
                });
            }
        },
        .str => |s| {
            if (!std.mem.eql(u8, s, to.str)) {
                try ops.append(allocator, .{
                    .op = .replace,
                    .path = try allocator.dupe(u8, path),
                    .value = .{ .str = try allocator.dupe(u8, to.str) },
                });
            }
        },
        .arr => |from_arr| {
            try diffArrays(allocator, ops, path, from_arr, to.arr);
        },
        .obj => |from_obj| {
            try diffObjects(allocator, ops, path, from_obj, to.obj);
        },
    }
}

fn diffArrays(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), path: []const u8, from: []Value, to: []Value) PatchError!void {
    // Use a simple algorithm: compute common prefix, then generate ops for differences
    // For optimal patches, a more sophisticated algorithm like LCS could be used

    const min_len = @min(from.len, to.len);

    // Diff elements that exist in both arrays
    for (0..min_len) |i| {
        const elem_path = try buildArrayPath(allocator, path, i);
        defer allocator.free(elem_path);
        try diffValues(allocator, ops, elem_path, from[i], to[i]);
    }

    // Handle extra elements in 'to' array - add them
    if (to.len > from.len) {
        for (from.len..to.len) |i| {
            const elem_path = try buildArrayPath(allocator, path, i);
            try ops.append(allocator, .{
                .op = .add,
                .path = elem_path,
                .value = try value_mod.clone(allocator, to[i]),
            });
        }
    }

    // Handle extra elements in 'from' array - remove them (in reverse order)
    if (from.len > to.len) {
        var i = from.len;
        while (i > to.len) {
            i -= 1;
            const elem_path = try buildArrayPath(allocator, path, i);
            try ops.append(allocator, .{
                .op = .remove,
                .path = elem_path,
            });
        }
    }
}

fn diffObjects(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), path: []const u8, from: []Member, to: []Member) PatchError!void {
    // Track which keys in 'to' we've processed
    var processed = std.StringHashMap(bool).init(allocator);
    defer processed.deinit();

    // Process keys in 'from'
    for (from) |fm| {
        const to_val = findMember(to, fm.k);
        if (to_val) |tv| {
            // Key exists in both - diff the values
            const member_path = try buildObjectPath(allocator, path, fm.k);
            defer allocator.free(member_path);
            try diffValues(allocator, ops, member_path, fm.v, tv.v);
            processed.put(fm.k, true) catch return error.OutOfMemory;
        } else {
            // Key removed
            const member_path = try buildObjectPath(allocator, path, fm.k);
            try ops.append(allocator, .{
                .op = .remove,
                .path = member_path,
            });
        }
    }

    // Process keys in 'to' that weren't in 'from'
    for (to) |tm| {
        if (processed.get(tm.k) == null and findMember(from, tm.k) == null) {
            // New key
            const member_path = try buildObjectPath(allocator, path, tm.k);
            try ops.append(allocator, .{
                .op = .add,
                .path = member_path,
                .value = try value_mod.clone(allocator, tm.v),
            });
        }
    }
}

fn buildArrayPath(allocator: std.mem.Allocator, base: []const u8, index: usize) ![]u8 {
    var buf: [32]u8 = undefined;
    const idx_str = std.fmt.bufPrint(&buf, "{d}", .{index}) catch unreachable;

    if (base.len == 0) {
        return std.fmt.allocPrint(allocator, "/{s}", .{idx_str});
    } else {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, idx_str });
    }
}

fn buildObjectPath(allocator: std.mem.Allocator, base: []const u8, key: []const u8) ![]u8 {
    // Escape key for JSON Pointer (~ becomes ~0, / becomes ~1)
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(allocator);

    for (key) |c| {
        if (c == '~') {
            escaped.appendSlice(allocator, "~0") catch return error.OutOfMemory;
        } else if (c == '/') {
            escaped.appendSlice(allocator, "~1") catch return error.OutOfMemory;
        } else {
            escaped.append(allocator, c) catch return error.OutOfMemory;
        }
    }

    const escaped_key = escaped.items;
    if (base.len == 0) {
        return std.fmt.allocPrint(allocator, "/{s}", .{escaped_key});
    } else {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, escaped_key });
    }
}

fn valuesEqual(a: Value, b: Value) bool {
    if (@intFromEnum(a) != @intFromEnum(b)) return false;

    switch (a) {
        .null => return true,
        .bool => |av| return av == b.bool,
        .num => |an| {
            // Compare number values properly
            const bn = b.num;
            if (an.sign != bn.sign) return false;
            // Simple lexeme comparison for now
            return std.mem.eql(u8, an.lexeme, bn.lexeme);
        },
        .str => |as| return std.mem.eql(u8, as, b.str),
        .arr => |aa| {
            const ba = b.arr;
            if (aa.len != ba.len) return false;
            for (aa, ba) |ai, bi| {
                if (!valuesEqual(ai, bi)) return false;
            }
            return true;
        },
        .obj => |ao| {
            const bo = b.obj;
            if (ao.len != bo.len) return false;
            for (ao) |am| {
                const found = findMember(bo, am.k);
                if (found) |f| {
                    if (!valuesEqual(am.v, f.v)) return false;
                } else {
                    return false;
                }
            }
            return true;
        },
    }
}

/// Serialize patch operations to a JSON Value for output
pub fn patchToValue(allocator: std.mem.Allocator, ops: []const Operation) PatchError!Value {
    var arr: std.ArrayList(Value) = .empty;
    errdefer {
        for (arr.items) |item| freeValue(allocator, item);
        arr.deinit(allocator);
    }

    for (ops) |op| {
        var members: std.ArrayList(Member) = .empty;
        errdefer members.deinit(allocator);

        // op field
        const op_str = switch (op.op) {
            .add => "add",
            .remove => "remove",
            .replace => "replace",
            .move => "move",
            .copy => "copy",
            .@"test" => "test",
        };
        try members.append(allocator, .{
            .k = try allocator.dupe(u8, "op"),
            .v = .{ .str = try allocator.dupe(u8, op_str) },
        });

        // path field
        try members.append(allocator, .{
            .k = try allocator.dupe(u8, "path"),
            .v = .{ .str = try allocator.dupe(u8, op.path) },
        });

        // value field (for add, replace, test)
        if (op.value) |val| {
            try members.append(allocator, .{
                .k = try allocator.dupe(u8, "value"),
                .v = try value_mod.clone(allocator, val),
            });
        }

        // from field (for move, copy)
        if (op.from) |from| {
            try members.append(allocator, .{
                .k = try allocator.dupe(u8, "from"),
                .v = .{ .str = try allocator.dupe(u8, from) },
            });
        }

        try arr.append(allocator, .{ .obj = try members.toOwnedSlice(allocator) });
    }

    return .{ .arr = try arr.toOwnedSlice(allocator) };
}

// ============================================================================
// RFC 7396 JSON Merge Patch
// ============================================================================

/// Apply a JSON Merge Patch (RFC 7396) to a document
/// Returns a new modified document (does not modify original)
pub fn mergePatch(allocator: std.mem.Allocator, target: Value, patch: Value) PatchError!Value {
    // If patch is not an object, it replaces the target entirely
    if (patch != .obj) {
        return try value_mod.clone(allocator, patch);
    }

    // Start with target (clone if object, otherwise start with empty object)
    var result: Value = if (target == .obj)
        try value_mod.clone(allocator, target)
    else
        .{ .obj = &.{} };
    errdefer freeValue(allocator, result);

    // Apply each patch member
    for (patch.obj) |patch_member| {
        if (patch_member.v == .null) {
            // Remove the key
            result = try removeKey(allocator, result, patch_member.k);
        } else {
            // Recursively merge
            const existing = findMember(result.obj, patch_member.k);
            const merged = if (existing) |e|
                try mergePatch(allocator, e.v, patch_member.v)
            else
                try value_mod.clone(allocator, patch_member.v);
            errdefer freeValue(allocator, merged);

            result = try setKey(allocator, result, patch_member.k, merged);
        }
    }

    return result;
}

/// Find a member by key
fn findMember(obj: []const Member, key: []const u8) ?*const Member {
    for (obj) |*m| {
        if (std.mem.eql(u8, m.k, key)) return m;
    }
    return null;
}

/// Remove a key from an object, returning a new object
fn removeKey(allocator: std.mem.Allocator, obj: Value, key: []const u8) PatchError!Value {
    if (obj != .obj) return try value_mod.clone(allocator, obj);

    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(allocator);

    for (obj.obj) |m| {
        if (!std.mem.eql(u8, m.k, key)) {
            try members.append(allocator, .{
                .k = try allocator.dupe(u8, m.k),
                .v = try value_mod.clone(allocator, m.v),
            });
        }
    }

    // Build the new backing slice FIRST. toOwnedSlice can fail with
    // OutOfMemory; if it does, the errdefer above still owns `members` and
    // `obj` is untouched, so the caller's errdefer can safely free `obj`
    // (which still aliases the caller's `result`) without a double-free.
    const new_obj = try members.toOwnedSlice(allocator);

    // Only now that the new slice is owned do we free the old object. No
    // fallible call remains after this point, so `obj` can never be left
    // dangling while the caller still references it.
    freeValue(allocator, obj);

    return .{ .obj = new_obj };
}

/// Set a key in an object, returning a new object
fn setKey(allocator: std.mem.Allocator, obj: Value, key: []const u8, value: Value) PatchError!Value {
    if (obj != .obj) {
        // Create new object with just this key
        var members: std.ArrayList(Member) = .empty;
        errdefer members.deinit(allocator);
        try members.append(allocator, .{
            .k = try allocator.dupe(u8, key),
            .v = value, // Take ownership of value
        });
        return .{ .obj = try members.toOwnedSlice(allocator) };
    }

    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(allocator);

    var found = false;
    for (obj.obj) |m| {
        if (std.mem.eql(u8, m.k, key)) {
            found = true;
            try members.append(allocator, .{
                .k = try allocator.dupe(u8, m.k),
                .v = value, // Take ownership of new value
            });
        } else {
            try members.append(allocator, .{
                .k = try allocator.dupe(u8, m.k),
                .v = try value_mod.clone(allocator, m.v),
            });
        }
    }

    if (!found) {
        try members.append(allocator, .{
            .k = try allocator.dupe(u8, key),
            .v = value, // Take ownership of value
        });
    }

    // Build the new backing slice FIRST. toOwnedSlice can fail with
    // OutOfMemory; if it does, the errdefer above still owns `members` and
    // `obj` is untouched, so the caller's errdefer can safely free `obj`
    // (which still aliases the caller's `result`) without a double-free.
    const new_obj = try members.toOwnedSlice(allocator);

    // Only now that the new slice is owned do we free the old object. No
    // fallible call remains after this point, so `obj` can never be left
    // dangling while the caller still references it.
    freeValue(allocator, obj);

    return .{ .obj = new_obj };
}

// ============================================================================
// Tests
// ============================================================================

test "patch add to object" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    const ops = [_]Operation{
        .{ .op = .add, .path = "/b", .value = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };

    const result = try apply(allocator, doc, &ops);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.obj.len);
}

test "patch remove from object" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
        .{ .k = "b", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    const ops = [_]Operation{
        .{ .op = .remove, .path = "/a" },
    };

    const result = try apply(allocator, doc, &ops);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.obj.len);
    try std.testing.expectEqualStrings("b", result.obj[0].k);
}

test "patch replace in object" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    const ops = [_]Operation{
        .{ .op = .replace, .path = "/a", .value = .{ .num = .{ .lexeme = "99", .sign = 1, .digits = "99", .exp10 = 0 } } },
    };

    const result = try apply(allocator, doc, &ops);
    defer freeValue(allocator, result);

    try std.testing.expectEqualStrings("99", result.obj[0].v.num.lexeme);
}

test "patch test operation success" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    const ops = [_]Operation{
        .{ .op = .@"test", .path = "/a", .value = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };

    const result = try apply(allocator, doc, &ops);
    defer freeValue(allocator, result);
    // Test doesn't modify, but should succeed
    try std.testing.expectEqual(@as(usize, 1), result.obj.len);
}

test "patch test operation failure" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    const ops = [_]Operation{
        .{ .op = .@"test", .path = "/a", .value = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };

    try std.testing.expectError(error.TestFailed, apply(allocator, doc, &ops));
}

// PERF-002 (partial): the `test` op is now evaluated in place by apply()
// (no whole-document clone). This test guards that a `test` op interleaved
// with a real mutation still validates correctly, still gates the patch on
// failure, and that the final result is an independently-owned tree (the
// std.testing.allocator catches any leak or double-free in the new path).
test "patch test op followed by mutation (PERF-002 in-place test path)" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const doc: Value = .{ .obj = &members };

    // Passing test, then add a key.
    {
        const ops = [_]Operation{
            .{ .op = .@"test", .path = "/a", .value = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
            .{ .op = .add, .path = "/b", .value = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
        };
        const result = try apply(allocator, doc, &ops);
        defer freeValue(allocator, result);
        try std.testing.expectEqual(@as(usize, 2), result.obj.len);
    }

    // Failing test must abort the whole patch (the trailing add never applies).
    {
        const ops = [_]Operation{
            .{ .op = .@"test", .path = "/a", .value = .{ .num = .{ .lexeme = "9", .sign = 1, .digits = "9", .exp10 = 0 } } },
            .{ .op = .add, .path = "/b", .value = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
        };
        try std.testing.expectError(error.TestFailed, apply(allocator, doc, &ops));
    }
}

test "patch add to array" {
    const allocator = std.testing.allocator;

    var items = [_]Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
        .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } },
    };
    const doc: Value = .{ .arr = &items };

    const ops = [_]Operation{
        .{ .op = .add, .path = "/-", .value = .{ .num = .{ .lexeme = "3", .sign = 1, .digits = "3", .exp10 = 0 } } },
    };

    const result = try apply(allocator, doc, &ops);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 3), result.arr.len);
}

// ============================================================================
// Merge Patch Tests
// ============================================================================

test "merge patch add new key" {
    const allocator = std.testing.allocator;

    var target_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const target: Value = .{ .obj = &target_members };

    var patch_members = [_]Member{
        .{ .k = "b", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const patch: Value = .{ .obj = &patch_members };

    const result = try mergePatch(allocator, target, patch);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.obj.len);
}

test "merge patch replace existing key" {
    const allocator = std.testing.allocator;

    var target_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const target: Value = .{ .obj = &target_members };

    var patch_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "99", .sign = 1, .digits = "99", .exp10 = 0 } } },
    };
    const patch: Value = .{ .obj = &patch_members };

    const result = try mergePatch(allocator, target, patch);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.obj.len);
    try std.testing.expectEqualStrings("99", result.obj[0].v.num.lexeme);
}

test "merge patch remove key with null" {
    const allocator = std.testing.allocator;

    var target_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
        .{ .k = "b", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const target: Value = .{ .obj = &target_members };

    var patch_members = [_]Member{
        .{ .k = "a", .v = .null },
    };
    const patch: Value = .{ .obj = &patch_members };

    const result = try mergePatch(allocator, target, patch);
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.obj.len);
    try std.testing.expectEqualStrings("b", result.obj[0].k);
}

test "merge patch non-object replaces target" {
    const allocator = std.testing.allocator;

    var target_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const target: Value = .{ .obj = &target_members };
    const patch: Value = .{ .str = "hello" };

    const result = try mergePatch(allocator, target, patch);
    defer freeValue(allocator, result);

    try std.testing.expectEqualStrings("hello", result.str);
}

// ============================================================================
// Diff Tests
// ============================================================================

test "diff identical objects" {
    const allocator = std.testing.allocator;

    var members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &members };
    const to: Value = .{ .obj = &members };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 0), ops.len);
}

test "diff object add key" {
    const allocator = std.testing.allocator;

    var from_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &from_members };

    var to_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
        .{ .k = "b", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const to: Value = .{ .obj = &to_members };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqual(OpType.add, ops[0].op);
    try std.testing.expectEqualStrings("/b", ops[0].path);
}

test "diff object remove key" {
    const allocator = std.testing.allocator;

    var from_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
        .{ .k = "b", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &from_members };

    var to_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const to: Value = .{ .obj = &to_members };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqual(OpType.remove, ops[0].op);
    try std.testing.expectEqualStrings("/b", ops[0].path);
}

test "diff object replace value" {
    const allocator = std.testing.allocator;

    var from_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &from_members };

    var to_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const to: Value = .{ .obj = &to_members };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqual(OpType.replace, ops[0].op);
    try std.testing.expectEqualStrings("/a", ops[0].path);
}

test "diff array add element" {
    const allocator = std.testing.allocator;

    var from_items = [_]Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
    };
    const from: Value = .{ .arr = &from_items };

    var to_items = [_]Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
        .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } },
    };
    const to: Value = .{ .arr = &to_items };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqual(OpType.add, ops[0].op);
    try std.testing.expectEqualStrings("/1", ops[0].path);
}

test "diff array remove element" {
    const allocator = std.testing.allocator;

    var from_items = [_]Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
        .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } },
    };
    const from: Value = .{ .arr = &from_items };

    var to_items = [_]Value{
        .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } },
    };
    const to: Value = .{ .arr = &to_items };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqual(OpType.remove, ops[0].op);
    try std.testing.expectEqualStrings("/1", ops[0].path);
}

test "diff round trip" {
    const allocator = std.testing.allocator;

    var from_members = [_]Member{
        .{ .k = "name", .v = .{ .str = "Alice" } },
        .{ .k = "age", .v = .{ .num = .{ .lexeme = "30", .sign = 1, .digits = "30", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &from_members };

    var to_members = [_]Member{
        .{ .k = "name", .v = .{ .str = "Bob" } },
        .{ .k = "age", .v = .{ .num = .{ .lexeme = "25", .sign = 1, .digits = "25", .exp10 = 0 } } },
        .{ .k = "city", .v = .{ .str = "NYC" } },
    };
    const to: Value = .{ .obj = &to_members };

    // Generate diff
    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    // Apply patch
    const patched = try apply(allocator, from, ops);
    defer freeValue(allocator, patched);

    // Verify result matches 'to'
    try std.testing.expectEqual(@as(usize, 3), patched.obj.len);

    // Check specific values
    var found_name = false;
    var found_city = false;
    for (patched.obj) |m| {
        if (std.mem.eql(u8, m.k, "name")) {
            try std.testing.expectEqualStrings("Bob", m.v.str);
            found_name = true;
        }
        if (std.mem.eql(u8, m.k, "city")) {
            try std.testing.expectEqualStrings("NYC", m.v.str);
            found_city = true;
        }
    }
    try std.testing.expect(found_name);
    try std.testing.expect(found_city);
}

test "diff to JSON value" {
    const allocator = std.testing.allocator;

    var from_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "1", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const from: Value = .{ .obj = &from_members };

    var to_members = [_]Member{
        .{ .k = "a", .v = .{ .num = .{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 } } },
    };
    const to: Value = .{ .obj = &to_members };

    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);

    const patch_value = try patchToValue(allocator, ops);
    defer freeValue(allocator, patch_value);

    try std.testing.expect(patch_value == .arr);
    try std.testing.expectEqual(@as(usize, 1), patch_value.arr.len);
    try std.testing.expect(patch_value.arr[0] == .obj);
}

// ============================================================================
// ASR-017 regression tests: setKey / removeKey must NOT free the incoming
// `obj` before the replacement backing slice is successfully obtained. If
// `toOwnedSlice` fails with OutOfMemory after the old `obj` was already freed,
// the caller's `errdefer freeValue(allocator, result)` would free that same
// (now dangling) memory a second time -> double-free / use-after-free.
//
// These tests use a guard allocator that PANICS on any free of a pointer that
// is not currently live (i.e. on a double-free), layered under a
// FailingAllocator so we can force OutOfMemory at a chosen allocation index --
// in particular at the `toOwnedSlice` call inside setKey/removeKey.
// ============================================================================

/// Allocator wrapper that tracks every live allocation and turns a free of an
/// unknown / already-freed pointer into a hard test failure (panic). This is
/// exactly the symptom of ASR-017: the caller frees `obj` a second time after
/// setKey/removeKey already freed it on the OOM path.
const DoubleFreeGuard = struct {
    backing: std.mem.Allocator,
    live: std.AutoHashMapUnmanaged(usize, usize) = .empty, // ptr -> len
    double_free_detected: bool = false,

    fn allocator(self: *DoubleFreeGuard) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = guardAlloc,
                .resize = guardResize,
                .remap = guardRemap,
                .free = guardFree,
            },
        };
    }

    fn guardAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *DoubleFreeGuard = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        // Recording the pointer must not itself fail the allocation contract;
        // if bookkeeping OOMs we still hand back the allocation but cannot track
        // it. Use the backing allocator so the map survives FailingAllocator.
        self.live.put(self.backing, @intFromPtr(p), len) catch {};
        return p;
    }

    fn guardResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *DoubleFreeGuard = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(mem, alignment, new_len, ra);
    }

    fn guardRemap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *DoubleFreeGuard = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawRemap(mem, alignment, new_len, ra) orelse return null;
        _ = self.live.remove(@intFromPtr(mem.ptr));
        self.live.put(self.backing, @intFromPtr(p), new_len) catch {};
        return p;
    }

    fn guardFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *DoubleFreeGuard = @ptrCast(@alignCast(ctx));
        if (!self.live.remove(@intFromPtr(mem.ptr))) {
            // Freeing memory that is not currently live == double-free / UAF.
            self.double_free_detected = true;
            @panic("ASR-017: double-free / use-after-free detected");
        }
        self.backing.rawFree(mem, alignment, ra);
    }

    /// Free any allocations still live (pre-existing intra-`members` leaks on
    /// OOM paths are out of scope for ASR-017) so the underlying testing
    /// allocator does not report them, and return how many were leaked.
    fn drainLeaks(self: *DoubleFreeGuard) usize {
        var leaked: usize = 0;
        var it = self.live.iterator();
        while (it.next()) |e| {
            const ptr: [*]u8 = @ptrFromInt(e.key_ptr.*);
            self.backing.rawFree(ptr[0..e.value_ptr.*], .@"1", @returnAddress());
            leaked += 1;
        }
        self.live.clearRetainingCapacity();
        self.live.deinit(self.backing);
        return leaked;
    }
};

/// Build an object Value {"x": "1", "y": "2"} owned by `a`. The exact contents
/// don't matter; we only need a heap-owned object whose backing slice will be
/// the `obj` argument to setKey/removeKey.
fn buildGuardObject(a: std.mem.Allocator) !Value {
    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(a);
    try members.append(a, .{ .k = try a.dupe(u8, "x"), .v = .{ .str = try a.dupe(u8, "1") } });
    try members.append(a, .{ .k = try a.dupe(u8, "y"), .v = .{ .str = try a.dupe(u8, "2") } });
    return .{ .obj = try members.toOwnedSlice(a) };
}

test "ASR-017 setKey: OOM at toOwnedSlice does not double-free obj" {
    // Sweep the failing allocation index across the whole setKey call. At every
    // forced-OOM point -- crucially including the final toOwnedSlice that builds
    // the replacement backing slice -- setKey must return OutOfMemory while
    // leaving `obj` (and the to-be-inserted `value`) untouched, so that the
    // test, mimicking the caller's `errdefer freeValue(allocator, result)`,
    // can free `obj` exactly once with no double-free.
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var guard = DoubleFreeGuard{ .backing = std.testing.allocator };
        const ga = guard.allocator();

        // obj and value are owned by the caller (the test) -- exactly the
        // ownership setKey assumes on its error path.
        const obj = try buildGuardObject(ga);
        const value: Value = .{ .str = try ga.dupe(u8, "new") };

        var failing = std.testing.FailingAllocator.init(ga, .{
            .fail_index = fail_index,
            .resize_fail_index = fail_index, // force toOwnedSlice's remap fast-path to fail too
        });
        const fa = failing.allocator();

        const res = setKey(fa, obj, "x", value);

        if (res) |new_val| {
            // Succeeded before hitting the fail index: setKey took ownership of
            // both obj and value, so we own only the returned value.
            freeValue(ga, new_val);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            // setKey failed: per its contract, obj and value are still owned by
            // us. Freeing obj here would PANIC via DoubleFreeGuard if setKey had
            // already freed it (the ASR-017 bug).
            freeValue(ga, obj);
            freeValue(ga, value);
        }

        try std.testing.expect(!guard.double_free_detected);
        _ = guard.drainLeaks();
    }
    // Ensure we actually exercised at least one OOM path (including the
    // toOwnedSlice one); otherwise the test would prove nothing.
    try std.testing.expect(saw_oom);
}

test "ASR-017 removeKey: OOM at toOwnedSlice does not double-free obj" {
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var guard = DoubleFreeGuard{ .backing = std.testing.allocator };
        const ga = guard.allocator();

        const obj = try buildGuardObject(ga);

        var failing = std.testing.FailingAllocator.init(ga, .{
            .fail_index = fail_index,
            .resize_fail_index = fail_index,
        });
        const fa = failing.allocator();

        const res = removeKey(fa, obj, "x");

        if (res) |new_val| {
            // removeKey took ownership of obj and returned a fresh object.
            freeValue(ga, new_val);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            // obj still owned by us; freeing it must NOT double-free.
            freeValue(ga, obj);
        }

        try std.testing.expect(!guard.double_free_detected);
        _ = guard.drainLeaks();
    }
    try std.testing.expect(saw_oom);
}

test "ASR-017 mergePatch under OOM sweep does not double-free" {
    // End-to-end: drive the real mergePatch (which calls setKey AND removeKey
    // via its `errdefer freeValue(allocator, result)` ownership model) under a
    // full OOM sweep. The DoubleFreeGuard panics on any double-free regardless
    // of which internal toOwnedSlice fails. Pre-existing intra-`members` leaks
    // on OOM paths are drained (they are out of scope for ASR-017).
    var fail_index: usize = 0;
    while (fail_index < 96) : (fail_index += 1) {
        var guard = DoubleFreeGuard{ .backing = std.testing.allocator };
        const ga = guard.allocator();

        // target {"a": "1", "keep": "k"}; patch replaces "a", removes "keep"
        // via null, and adds "b" -- exercising setKey and removeKey.
        var target_members = [_]Member{
            .{ .k = "a", .v = .{ .str = "1" } },
            .{ .k = "keep", .v = .{ .str = "k" } },
        };
        const target: Value = .{ .obj = &target_members };

        var patch_members = [_]Member{
            .{ .k = "a", .v = .{ .str = "2" } },
            .{ .k = "keep", .v = .null },
            .{ .k = "b", .v = .{ .str = "3" } },
        };
        const patch: Value = .{ .obj = &patch_members };

        var failing = std.testing.FailingAllocator.init(ga, .{
            .fail_index = fail_index,
            .resize_fail_index = fail_index,
        });
        const fa = failing.allocator();

        if (mergePatch(fa, target, patch)) |result| {
            freeValue(ga, result);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }

        try std.testing.expect(!guard.double_free_detected);
        _ = guard.drainLeaks();
    }
}

fn parseTestValue(arena: *std.heap.ArenaAllocator, text: []const u8) !Value {
    var err = json.ParseError.init();
    const doc = try json.parse(arena.allocator(), text, .{}, &err);
    return doc.root;
}

/// Applies the patch with an allocator that reports leaks.
fn expectPatched(expected: PatchError![]const u8, document: []const u8, patch: []const u8) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("{s} to {s}\n", .{ patch[0..@min(patch.len, 200)], document[0..@min(document.len, 80)] });
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = try parseTestValue(&arena, document);
    const ops = try parsePatch(arena.allocator(), try parseTestValue(&arena, patch));
    if (expected) |text| {
        const result = try apply(allocator, doc, ops);
        defer freeValue(allocator, result);
        const written = try json.stringify(allocator, result);
        defer allocator.free(written);
        try std.testing.expectEqualStrings(text, written);
    } else |err| {
        try std.testing.expectError(err, apply(allocator, doc, ops));
    }
    // The document never changes.
    const before = try parseTestValue(&arena, document);
    try std.testing.expect(doc.eql(before));
}

test "copies of the document cannot grow without limit" {
    const allocator = std.testing.allocator;
    var patch: std.ArrayList(u8) = .empty;
    defer patch.deinit(allocator);
    try patch.append(allocator, '[');
    for (0..20) |i| {
        try patch.print(allocator, "{s}{{\"op\":\"copy\",\"from\":\"\",\"path\":\"/{d}\"}}", .{ if (i == 0) "" else ",", i });
    }
    try patch.append(allocator, ']');
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = try parseTestValue(&arena, "{\"a\":1}");
    const ops = try parsePatch(arena.allocator(), try parseTestValue(&arena, patch.items));
    try std.testing.expectError(error.LimitExceeded, @as(anyerror!Value, apply(allocator, doc, ops)));
}

test "failed operations free everything" {
    const doc = "{\"a\":[1,{\"b\":\"text\"}],\"c\":2}";
    for ([_][]const u8{
        "[{\"op\":\"remove\",\"path\":\"/none\"}]",
        "[{\"op\":\"remove\",\"path\":\"/a/1/none\"}]",
        "[{\"op\":\"remove\",\"path\":\"/a/7\"}]",
        "[{\"op\":\"replace\",\"path\":\"/a/7\",\"value\":0}]",
        "[{\"op\":\"add\",\"path\":\"/none/x\",\"value\":0}]",
        "[{\"op\":\"add\",\"path\":\"/a/3\",\"value\":0}]",
        "[{\"op\":\"add\",\"path\":\"/c/x\",\"value\":0}]",
        "[{\"op\":\"copy\",\"from\":\"/c\",\"path\":\"/a/1/x/y\"}]",
        "[{\"op\":\"move\",\"from\":\"/a\",\"path\":\"/a/1/x\"}]",
        "[{\"op\":\"add\",\"path\":\"/d\",\"value\":[1,2]},{\"op\":\"test\",\"path\":\"/none\",\"value\":0}]",
    }) |patch| {
        try expectPatched(error.PathNotFound, doc, patch);
    }
}

fn applyUnderTest(allocator: std.mem.Allocator, doc: Value, ops: []const Operation) !void {
    freeValue(allocator, try apply(allocator, doc, ops));
}

test "patching frees everything when memory runs out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parseTestValue(&arena, "{\"a\":[1,{\"b\":\"text\"}],\"c\":2,\"d\":null}");
    const ops = try parsePatch(arena.allocator(), try parseTestValue(&arena,
        \\[{"op":"add","path":"/a/1/~0x","value":{"y":[1.5]}},
        \\ {"op":"copy","from":"/a","path":"/e"},
        \\ {"op":"move","from":"/a/0","path":"/f"},
        \\ {"op":"replace","path":"/c","value":"z"},
        \\ {"op":"remove","path":"/e/1"}]
    ));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, applyUnderTest, .{ doc, ops });
}

test "operations at the root work like below it" {
    try expectPatched("{\"a\":2}", "{\"a\":1}", "[{\"op\":\"add\",\"path\":\"/a\",\"value\":2}]");
    try expectPatched("{\"p\":1}", "{}",
        \\[{"op":"add","path":"/p","value":1},{"op":"copy","from":"/p","path":"/p"},
        \\ {"op":"move","from":"/p","path":"/p"},{"op":"test","path":"/p","value":1.0}]
    );
    try expectPatched("{\"b\":1}", "{\"a\":1,\"b\":2}", "[{\"op\":\"move\",\"from\":\"/a\",\"path\":\"/b\"}]");
    try expectPatched("{}", "[1]", "[{\"op\":\"replace\",\"path\":\"\",\"value\":{}}]");
    try expectPatched("{\"\":{\"\":2}}", "{\"\":{}}", "[{\"op\":\"add\",\"path\":\"//\",\"value\":2}]");
    try expectPatched("[0,1,2,3]", "[1,9,3]",
        \\[{"op":"add","path":"/0","value":0},{"op":"replace","path":"/2","value":2},
        \\ {"op":"remove","path":"/3"},{"op":"add","path":"/-","value":3}]
    );
}

test "array indexes are digits without leading zeros" {
    for ([_][]const u8{ "01", "+1", "1_0", "-0", "", "99999999999999999999999" }) |index| {
        var buf: [100]u8 = undefined;
        const patch = try std.fmt.bufPrint(&buf, "[{{\"op\":\"remove\",\"path\":\"/{s}\"}}]", .{index});
        try expectPatched(error.InvalidPath, "[0,1,2,3,4,5,6,7,8,9,10]", patch);
    }
}

test "limits of a patch" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = try parseTestValue(&arena, "{\"a\":[\"0123456789\",[[1]]],\"b\":{}}");
    const ops = try parsePatch(arena.allocator(), try parseTestValue(&arena,
        \\[{"op":"copy","from":"/a","path":"/b/cc"},{"op":"add","path":"/d","value":[true]},{"op":"test","path":"/d","value":[true]}]
    ));
    const enough: ApplyOptions = .{ .max_nodes = 7, .max_bytes = 15, .max_depth = 5, .max_steps = 1000 };
    freeValue(allocator, try applyWithOptions(allocator, doc, ops, enough));
    var less = [_]ApplyOptions{enough} ** 4;
    less[0].max_nodes = 6;
    less[1].max_bytes = 14;
    less[2].max_depth = 4;
    less[3].max_steps = 15;
    for (less) |options| {
        try std.testing.expectError(error.LimitExceeded, applyWithOptions(allocator, doc, ops, options));
    }
}

test "names that occur twice are treated as one" {
    var members = [_]Member{
        .{ .k = "a", .v = .{ .bool = true } },
        .{ .k = "b", .v = .null },
        .{ .k = "a", .v = .{ .bool = false } },
    };
    const doc: Value = .{ .obj = &members };
    const allocator = std.testing.allocator;
    const set = try apply(allocator, doc, &.{.{ .op = .replace, .path = "/a", .value = .null }});
    defer freeValue(allocator, set);
    try std.testing.expectEqual(@as(usize, 2), set.obj.len);
    const removed = try apply(allocator, doc, &.{.{ .op = .remove, .path = "/a" }});
    defer freeValue(allocator, removed);
    try std.testing.expectEqual(@as(usize, 1), removed.obj.len);
    try std.testing.expectEqualStrings("b", removed.obj[0].k);
}
