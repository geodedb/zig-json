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

/// Copy a value with everything it refers to.
pub fn clone(allocator: Allocator, value: Value) Allocator.Error!Value {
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
                copy.* = try clone(allocator, item);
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
                copy.* = try cloneMember(allocator, m.k, m.v);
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
