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
const value_compare = @import("value_compare.zig");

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
                if (!try value_compare.eql(self, actual.*, expected)) return error.TestFailed;
            },
        }
    }

    pub fn step(self: *Patcher, count: u64) error{LimitExceeded}!void {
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

/// Append an operation with a copy of `value`. `path` belongs to the
/// operations, also after an error.
fn appendOperation(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), op: OpType, path: []const u8, value: ?Value) PatchError!void {
    errdefer allocator.free(path);
    try ops.ensureUnusedCapacity(allocator, 1);
    const copy = if (value) |v| try value_mod.clone(allocator, v) else null;
    ops.appendAssumeCapacity(.{ .op = op, .path = path, .value = copy });
}

fn diffValues(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), path: []const u8, from: Value, to: Value) PatchError!void {
    // If types differ or both are primitives, check for difference
    if (@intFromEnum(from) != @intFromEnum(to)) {
        try appendOperation(allocator, ops, .replace, try allocator.dupe(u8, path), to);
        return;
    }

    switch (from) {
        .null => {
            // Both are null, no change
        },
        .bool => |b| {
            if (b != to.bool) {
                try appendOperation(allocator, ops, .replace, try allocator.dupe(u8, path), to);
            }
        },
        .num => {
            // Nobody knows whether numbers with such exponents are equal.
            const unknown = number_mod.split(from.num).saturated() and
                !std.mem.eql(u8, from.num.lexeme, to.num.lexeme);
            if (unknown or number_mod.compare(from.num, to.num) != 0) {
                try appendOperation(allocator, ops, .replace, try allocator.dupe(u8, path), to);
            }
        },
        .str => |s| {
            if (!std.mem.eql(u8, s, to.str)) {
                try appendOperation(allocator, ops, .replace, try allocator.dupe(u8, path), to);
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
            try appendOperation(allocator, ops, .add, elem_path, to[i]);
        }
    }

    // Handle extra elements in 'from' array - remove them (in reverse order)
    if (from.len > to.len) {
        var i = from.len;
        while (i > to.len) {
            i -= 1;
            const elem_path = try buildArrayPath(allocator, path, i);
            try appendOperation(allocator, ops, .remove, elem_path, null);
        }
    }
}

fn diffObjects(allocator: std.mem.Allocator, ops: *std.ArrayList(Operation), path: []const u8, from: []Member, to: []Member) PatchError!void {
    const from_index = try value_mod.KeyIndex.init(allocator, from);
    defer from_index.deinit(allocator);
    const to_index = try value_mod.KeyIndex.init(allocator, to);
    defer to_index.deinit(allocator);

    // Process keys in 'from'. Of members with the same name the last one counts,
    // and one operation changes them all.
    for (from, 0..) |fm, from_i| {
        if (from_index.findLast(fm.k) != from_i) continue;
        if (to_index.findLast(fm.k)) |i| {
            // Key exists in both - diff the values
            const member_path = try buildObjectPath(allocator, path, fm.k);
            if (from_index.isRepeated(fm.k)) {
                // A path into them would refer to the first one.
                try appendOperation(allocator, ops, .replace, member_path, to[i].v);
                continue;
            }
            defer allocator.free(member_path);
            try diffValues(allocator, ops, member_path, fm.v, to[i].v);
        } else {
            // Key removed
            const member_path = try buildObjectPath(allocator, path, fm.k);
            try appendOperation(allocator, ops, .remove, member_path, null);
        }
    }

    // Process keys in 'to' that weren't in 'from'
    for (to) |tm| {
        if (from_index.findLast(tm.k) == null) {
            // New key
            const member_path = try buildObjectPath(allocator, path, tm.k);
            try appendOperation(allocator, ops, .add, member_path, tm.v);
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

/// Serialize patch operations to a JSON Value for output
pub fn patchToValue(allocator: std.mem.Allocator, ops: []const Operation) PatchError!Value {
    var arr: std.ArrayList(Value) = .empty;
    errdefer {
        for (arr.items) |item| freeValue(allocator, item);
        arr.deinit(allocator);
    }

    for (ops) |op| {
        try arr.ensureUnusedCapacity(allocator, 1);
        var members: [4]Member = undefined;
        members[0] = .{ .k = "op", .v = .{ .str = @tagName(op.op) } };
        members[1] = .{ .k = "path", .v = .{ .str = op.path } };
        var len: usize = 2;
        // value field (for add, replace, test)
        if (op.value) |val| {
            members[len] = .{ .k = "value", .v = val };
            len += 1;
        }
        // from field (for move, copy)
        if (op.from) |from| {
            members[len] = .{ .k = "from", .v = .{ .str = from } };
            len += 1;
        }
        arr.appendAssumeCapacity(try value_mod.clone(allocator, .{ .obj = members[0..len] }));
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
    if (patch != .obj) return value_mod.clone(allocator, patch);

    const old: []const Member = if (target == .obj) target.obj else &.{};
    const old_index = try value_mod.KeyIndex.init(allocator, old);
    defer old_index.deinit(allocator);
    const patch_index = try value_mod.KeyIndex.init(allocator, patch.obj);
    defer patch_index.deinit(allocator);

    var members: std.ArrayList(Member) = .empty;
    errdefer {
        for (members.items) |m| value_mod.freeMember(allocator, m);
        members.deinit(allocator);
    }
    for (old) |m| {
        const change = if (patch_index.findLast(m.k)) |i| patch.obj[i].v else {
            try members.ensureUnusedCapacity(allocator, 1);
            members.appendAssumeCapacity(try value_mod.cloneMember(allocator, m.k, m.v));
            continue;
        };
        if (change != .null) try appendMerged(allocator, &members, m.k, m.v, change);
    }
    for (patch.obj, 0..) |m, i| {
        if (m.v == .null or old_index.findLast(m.k) != null) continue;
        // Of members with the same name the last one counts.
        if (patch_index.findLast(m.k) != i) continue;
        // Nested nulls must not get into the document.
        try appendMerged(allocator, &members, m.k, .null, m.v);
    }
    return .{ .obj = try members.toOwnedSlice(allocator) };
}

fn appendMerged(allocator: std.mem.Allocator, members: *std.ArrayList(Member), key: []const u8, target: Value, patch: Value) PatchError!void {
    try members.ensureUnusedCapacity(allocator, 1);
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    members.appendAssumeCapacity(.{ .k = k, .v = try mergePatch(allocator, target, patch) });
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
/// exactly the symptom of ASR-017.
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

    /// Free any allocations still live and return how many were leaked.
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

test "ASR-017 mergePatch under OOM sweep does not double-free" {
    // Drive mergePatch under a full OOM sweep. The DoubleFreeGuard panics on
    // any double-free regardless of which allocation fails.
    var fail_index: usize = 0;
    while (fail_index < 96) : (fail_index += 1) {
        var guard = DoubleFreeGuard{ .backing = std.testing.allocator };
        const ga = guard.allocator();

        // target {"a": "1", "keep": "k"}; patch replaces "a", removes "keep"
        // via null, and adds "b".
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
        try std.testing.expectEqual(@as(usize, 0), guard.drainLeaks());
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

fn expectMerged(expected: []const u8, target: []const u8, patch: []const u8) !void {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = try mergePatch(allocator, try parseTestValue(&arena, target), try parseTestValue(&arena, patch));
    defer freeValue(allocator, result);
    const written = try json.stringify(allocator, result);
    defer allocator.free(written);
    try std.testing.expectEqualStrings(expected, written);
}

test "merge patches never add null" {
    try expectMerged("{\"a\":{\"bb\":{}}}", "{}", "{\"a\":{\"bb\":{\"ccc\":null}}}");
    try expectMerged("{\"a\":{\"b\":1}}", "[1]", "{\"a\":{\"b\":1,\"c\":null}}");
    try expectMerged("{\"a\":{\"b\":1}}", "{\"a\":7}", "{\"a\":{\"b\":1,\"c\":null}}");
    try expectMerged("{\"n\":null,\"a\":[null]}", "{\"n\":null,\"x\":1}", "{\"x\":null,\"a\":[null]}");
}

fn mergeUnderTest(allocator: std.mem.Allocator, doc: Value, patch: Value) !void {
    freeValue(allocator, try mergePatch(allocator, doc, patch));
}

test "merging frees everything when memory runs out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parseTestValue(&arena, "{\"a\":[1,{\"b\":\"text\"}],\"c\":2,\"d\":{\"e\":1}}");
    const patch = try parseTestValue(&arena, "{\"a\":{\"x\":1},\"c\":null,\"d\":{\"e\":\"f\"},\"n\":{\"m\":[2]}}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mergeUnderTest, .{ doc, patch });
}

test "merging many members takes linear memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const members = try arena.allocator().alloc(Member, 2000);
    for (members, 0..) |*m, i| m.* = .{ .k = try std.fmt.allocPrint(arena.allocator(), "{d}", .{i}), .v = .{ .bool = true } };
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const merged = try mergePatch(counting.allocator(), .{ .obj = &.{} }, .{ .obj = members });
    defer freeValue(counting.allocator(), merged);
    try std.testing.expectEqual(members.len, merged.obj.len);
    try std.testing.expect(counting.allocated_bytes < 1 << 20);
}

fn diffUnderTest(allocator: std.mem.Allocator, from: Value, to: Value) !void {
    const ops = try diff(allocator, from, to);
    defer freeDiffOperations(allocator, ops);
    const value = try patchToValue(allocator, ops);
    defer freeValue(allocator, value);
    allocator.free(try parsePatch(allocator, value));
}

test "comparing frees everything when memory runs out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const from = try parseTestValue(&arena, "{\"a\":[1,2,\"x\"],\"b\":true,\"c\":\"y\",\"d\":[1,2],\"e\":1}");
    const to = try parseTestValue(&arena, "{\"a\":[1,3],\"b\":false,\"c\":\"z\",\"d\":[1,2,[5]],\"f/~\":{\"g\":[]}}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, diffUnderTest, .{ from, to });
}

test "numbers with the same value do not differ" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const from = try parseTestValue(&arena, "[1.0,100,-0.5]");
    const ops = try diff(arena.allocator(), from, try parseTestValue(&arena, "[1,1e2,-5e-1]"));
    try std.testing.expectEqual(@as(usize, 0), ops.len);
    const other = try diff(arena.allocator(), from, try parseTestValue(&arena, "[1,1e2,5e-1]"));
    try std.testing.expectEqual(@as(usize, 1), other.len);
}

const TestDocs = struct {
    a: json.Document,
    b: json.Document,

    fn init(a: []const u8, b: []const u8) !TestDocs {
        var err: json.ParseError = undefined;
        const options: json.ParseOptions = .{ .unique_keys = false };
        var first = try json.parse(std.testing.allocator, a, options, &err);
        errdefer first.deinit();
        return .{ .a = first, .b = try json.parse(std.testing.allocator, b, options, &err) };
    }

    fn deinit(self: *TestDocs) void {
        self.a.deinit();
        self.b.deinit();
    }
};

test "SONNY-8483: the test operation compares like the validator" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "{\"role\":\"user\",\"role\":\"admin\"}", "{\"role\":\"user\",\"role\":\"user\"}", false },
        .{ "{\"role\":\"user\",\"role\":\"user\"}", "{\"role\":\"user\",\"admin\":true}", false },
        .{ "{\"role\":\"user\",\"admin\":true}", "{\"role\":\"user\",\"role\":\"user\"}", false },
        .{ "{\"a\":[1,{\"b\":2}],\"c\":3}", "{\"c\":3.0,\"a\":[1e0,{\"b\":2}]}", true },
    }) |case| {
        var docs = try TestDocs.init(case[0], case[1]);
        defer docs.deinit();
        const ops = [_]Operation{.{ .op = .@"test", .path = "", .value = docs.b.root }};
        if (case[2]) {
            freeValue(a, try apply(a, docs.a.root, &ops));
        } else {
            try std.testing.expectError(error.TestFailed, apply(a, docs.a.root, &ops));
        }
    }

    // Nobody knows whether these numbers are equal.
    var docs = try TestDocs.init("1e99999999998", "1e99999999999");
    defer docs.deinit();
    const ops = [_]Operation{.{ .op = .@"test", .path = "", .value = docs.b.root }};
    try std.testing.expectError(error.LimitExceeded, apply(a, docs.a.root, &ops));
}

test "SONNY-8483: the test operation accepts large equal objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const members = try a.alloc(Member, 100_000);
    for (members, 0..) |*m, i| m.* = .{ .k = try std.fmt.allocPrint(a, "{d}", .{i}), .v = .null };
    const doc: Value = .{ .obj = members };
    const ops = [_]Operation{.{ .op = .@"test", .path = "", .value = doc }};
    _ = try applyWithOptions(a, doc, &ops, .{ .max_steps = 1_000_000 });
}

test "SONNY-8483: diff of objects with repeated names and of huge numbers" {
    const a = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "{\"a\":1,\"a\":2,\"b\":3}", "{\"b\":3}", "{\"b\":3}" },
        .{ "{\"a\":1,\"a\":2}", "{\"a\":2}", "{\"a\":2}" },
        .{ "{\"a\":1,\"a\":2}", "{\"a\":3}", "{\"a\":3}" },
        .{ "{\"a\":{\"x\":1},\"a\":{\"x\":2}}", "{\"a\":{\"x\":3}}", "{\"a\":{\"x\":3}}" },
        .{ "{\"b\":0}", "{\"b\":0,\"a\":1,\"a\":2}", "{\"b\":0,\"a\":2}" },
        .{ "[1e99999999998]", "[1e99999999999]", "[1e99999999999]" },
    }) |case| {
        errdefer std.debug.print("{s} -> {s}\n", .{ case[0], case[1] });
        var docs = try TestDocs.init(case[0], case[1]);
        defer docs.deinit();
        const ops = try diff(a, docs.a.root, docs.b.root);
        defer freeDiffOperations(a, ops);
        const result = try apply(a, docs.a.root, ops);
        defer freeValue(a, result);
        const text = try json.stringify(a, result);
        defer a.free(text);
        try std.testing.expectEqualStrings(case[2], text);
    }
    var docs = try TestDocs.init("[1e99999999999,1]", "[1e99999999999,1.0]");
    defer docs.deinit();
    const ops = try diff(a, docs.a.root, docs.b.root);
    defer freeDiffOperations(a, ops);
    try std.testing.expectEqual(0, ops.len);
}
