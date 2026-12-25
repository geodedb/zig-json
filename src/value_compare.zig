// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Comparing JSON values within a budget.
//!
//! `budget` is a pointer to a struct with a method `step(n: u64)` that accounts
//! for `n` steps, or returns an error when there are not as many left. A step is
//! about one comparison of two short values.

const std = @import("std");
const json = @import("json.zig");
const number_mod = @import("number.zig");
const Value = json.Value;

fn BudgetError(comptime Budget: type) type {
    const Step = @TypeOf(std.meta.Child(Budget).step);
    return @typeInfo(@typeInfo(Step).@"fn".return_type.?).error_union.error_set;
}

/// `Value.eql`, accounting for every comparison: that of two objects takes up
/// to the product of their sizes.
pub fn eql(budget: anytype, a: Value, b: Value) BudgetError(@TypeOf(budget))!bool {
    try budget.step(1);
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .null, .bool => return a.eql(b),
        .num => |n| {
            // `Value.eql` reads both to the end.
            try budget.step(n.digits.len / 16 + b.num.digits.len / 16);
            return a.eql(b);
        },
        .str => |str| return eqlStr(budget, str, b.str),
        .arr => |items| {
            if (items.len != b.arr.len) return false;
            for (items, b.arr) |x, y| if (!try eql(budget, x, y)) return false;
            return true;
        },
        .obj => |obj| {
            if (obj.len != b.obj.len) return false;
            for (obj) |m| {
                const other = try findMember(budget, b.obj, m.k) orelse return false;
                if (!try eql(budget, m.v, other)) return false;
            }
            return true;
        },
    }
}

fn eqlStr(budget: anytype, a: []const u8, b: []const u8) BudgetError(@TypeOf(budget))!bool {
    if (a.len != b.len) return false;
    try budget.step(a.len / 64);
    return std.mem.eql(u8, a, b);
}

/// The value of the first member of `obj` with the key `key`.
pub fn findMember(budget: anytype, obj: []const json.Member, key: []const u8) BudgetError(@TypeOf(budget))!?Value {
    for (obj, 0..) |m, i| {
        // Skipping a key costs less than a step.
        if (i % 4 == 0) try budget.step(1);
        if (try eqlStr(budget, m.k, key)) return m.v;
    }
    return null;
}

/// A hash that is the same for values that are equal per `Value.eql`.
pub fn hash(budget: anytype, v: Value) BudgetError(@TypeOf(budget))!u64 {
    // fips-exempt: non-security — finds candidates for a comparison.
    var hasher = std.hash.Wyhash.init(@intFromEnum(std.meta.activeTag(v)));
    try budget.step(2);
    switch (v) {
        .null => {},
        .bool => |b| hasher.update(&.{@intFromBool(b)}),
        .num => |n| {
            try budget.step(n.digits.len / 16);
            const parts = number_mod.split(n);
            hasher.update(parts.int);
            hasher.update(parts.frac);
            hasher.update(std.mem.asBytes(&parts.exp));
            hasher.update(std.mem.asBytes(&parts.sign));
        },
        .str => |str| {
            try budget.step(str.len / 64);
            hasher.update(str);
        },
        .arr => |items| for (items) |item| hasher.update(std.mem.asBytes(&try hash(budget, item))),
        .obj => |obj| {
            // The order of the members does not matter.
            var sum: u64 = 0;
            for (obj) |m| {
                try budget.step(m.k.len / 64);
                sum +%= std.hash.Wyhash.hash(try hash(budget, m.v), m.k);
            }
            hasher.update(std.mem.asBytes(&sum));
        },
    }
    return hasher.final();
}
