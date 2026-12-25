// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Ownership of `json.Value` trees that no arena holds.
//!
//! `free` accepts what `clone` and `number` return, and numbers whose digits
//! are a part of their lexeme.

const std = @import("std");
const json = @import("json.zig");
const number_mod = @import("number.zig");

const Allocator = std.mem.Allocator;
const Value = json.Value;

/// The normalized number for a JSON number lexeme, which is copied.
pub fn number(allocator: Allocator, text: []const u8) Allocator.Error!Value {
    const lexeme = try allocator.dupe(u8, text);
    errdefer allocator.free(lexeme);
    return .{ .num = try number_mod.parseNumber(lexeme, allocator) };
}

/// Finds the members of an object by their names. Its cost does not depend on
/// the names, as that of a hash map does.
pub const KeyIndex = struct {
    members: []const json.Member,
    /// Positions in `members`, ordered by name and position
    order: []usize,

    pub fn init(allocator: Allocator, members: []const json.Member) Allocator.Error!KeyIndex {
        const order = try allocator.alloc(usize, members.len);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sortUnstable(usize, order, members, lessThan);
        return .{ .members = members, .order = order };
    }

    pub fn deinit(self: KeyIndex, allocator: Allocator) void {
        allocator.free(self.order);
    }

    fn lessThan(members: []const json.Member, a: usize, b: usize) bool {
        return switch (std.mem.order(u8, members[a].k, members[b].k)) {
            .lt => true,
            .eq => a < b,
            .gt => false,
        };
    }

    /// Whether there is more than one member with the name `key`
    pub fn isRepeated(self: KeyIndex, key: []const u8) bool {
        const end = self.endOf(key);
        return end >= 2 and std.mem.eql(u8, self.members[self.order[end - 2]].k, key);
    }

    fn endOf(self: KeyIndex, key: []const u8) usize {
        return std.sort.upperBound(usize, self.order, Context{ .members = self.members, .key = key }, Context.compare);
    }

    /// The position of the last member with the name `key`
    pub fn findLast(self: KeyIndex, key: []const u8) ?usize {
        const end = self.endOf(key);
        if (end == 0) return null;
        const i = self.order[end - 1];
        return if (std.mem.eql(u8, self.members[i].k, key)) i else null;
    }

    const Context = struct {
        members: []const json.Member,
        key: []const u8,

        fn compare(self: Context, i: usize) std.math.Order {
            return std.mem.order(u8, self.key, self.members[i].k);
        }
    };
};

/// Whether `text` is a number in the grammar of RFC 8259.
pub fn isNumberLexeme(text: []const u8) bool {
    var rest = if (std.mem.startsWith(u8, text, "-")) text[1..] else text;
    const integer = countDigits(rest);
    if (integer == 0 or (integer > 1 and rest[0] == '0')) return false;
    rest = rest[integer..];
    if (rest.len > 0 and rest[0] == '.') {
        const fraction = countDigits(rest[1..]);
        if (fraction == 0) return false;
        rest = rest[1 + fraction ..];
    }
    if (rest.len == 0) return true;
    if (rest[0] != 'e' and rest[0] != 'E') return false;
    rest = rest[1..];
    if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) rest = rest[1..];
    return rest.len > 0 and countDigits(rest) == rest.len;
}

fn countDigits(text: []const u8) usize {
    for (text, 0..) |c, i| if (!std.ascii.isDigit(c)) return i;
    return text.len;
}

/// Whether two members have the same name.
pub fn hasDuplicateKeys(allocator: Allocator, members: []const json.Member) Allocator.Error!bool {
    if (members.len < 2) return false;
    if (members.len > 16) {
        const index = try KeyIndex.init(allocator, members);
        defer index.deinit(allocator);
        for (index.order[0 .. members.len - 1], index.order[1..]) |a, b| {
            if (std.mem.eql(u8, members[a].k, members[b].k)) return true;
        }
        return false;
    }
    for (members[1..], 1..) |m, i| {
        for (members[0..i]) |other| if (std.mem.eql(u8, m.k, other.k)) return true;
    }
    return false;
}

/// Copy a value with everything it refers to.
pub fn clone(allocator: Allocator, value: Value) Allocator.Error!Value {
    return cloneBounded(allocator, value, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.DepthLimit => unreachable,
    };
}

/// `clone` for values that may be nested too deeply or refer to themselves.
/// Fails with `DepthLimit` if more than `levels` arrays and objects are nested.
pub fn cloneBounded(allocator: Allocator, value: Value, levels: usize) (Allocator.Error || error{DepthLimit})!Value {
    if (levels == 0 and (value == .arr or value == .obj)) return error.DepthLimit;
    switch (value) {
        .null, .bool => return value,
        .num => |n| {
            const lexeme = try allocator.dupe(u8, n.lexeme);
            errdefer allocator.free(lexeme);
            return .{ .num = .{
                .lexeme = lexeme,
                .sign = n.sign,
                .digits = try allocator.dupe(u8, n.digits),
                .exp10 = n.exp10,
            } };
        },
        .str => |s| return .{ .str = try allocator.dupe(u8, s) },
        .arr => |arr| {
            const items = try allocator.alloc(Value, arr.len);
            var done: usize = 0;
            errdefer {
                for (items[0..done]) |item| free(allocator, item);
                allocator.free(items);
            }
            for (arr, items) |item, *copy| {
                copy.* = try cloneBounded(allocator, item, levels - 1);
                done += 1;
            }
            return .{ .arr = items };
        },
        .obj => |obj| {
            const members = try allocator.alloc(json.Member, obj.len);
            var done: usize = 0;
            errdefer {
                for (members[0..done]) |m| freeMember(allocator, m);
                allocator.free(members);
            }
            for (obj, members) |m, *copy| {
                const k = try allocator.dupe(u8, m.k);
                errdefer allocator.free(k);
                copy.* = .{ .k = k, .v = try cloneBounded(allocator, m.v, levels - 1) };
                done += 1;
            }
            return .{ .obj = members };
        },
    }
}

/// A member with copies of `key` and `value`.
pub fn cloneMember(allocator: Allocator, key: []const u8, value: Value) Allocator.Error!json.Member {
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    return .{ .k = k, .v = try clone(allocator, value) };
}

/// Free a value with everything it refers to.
pub fn free(allocator: Allocator, value: Value) void {
    switch (value) {
        .null, .bool => {},
        .num => |n| {
            if (!isPartOf(n.digits, n.lexeme)) allocator.free(n.digits);
            allocator.free(n.lexeme);
        },
        .str => |s| allocator.free(s),
        .arr => |arr| {
            for (arr) |item| free(allocator, item);
            allocator.free(arr);
        },
        .obj => |obj| {
            for (obj) |m| freeMember(allocator, m);
            allocator.free(obj);
        },
    }
}

pub fn freeMember(allocator: Allocator, member: json.Member) void {
    allocator.free(member.k);
    free(allocator, member.v);
}

fn isPartOf(part: []const u8, whole: []const u8) bool {
    const start = @intFromPtr(part.ptr);
    return start >= @intFromPtr(whole.ptr) and start < @intFromPtr(whole.ptr) + whole.len;
}
