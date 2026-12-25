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

/// Whether `a` and `b` are equal, accounting for every comparison: that of two
/// objects with a different order takes up to the product of their sizes. Members are equal in any
/// order, but those with the same name must be in the same one. With exponents
/// beyond the limit of `Number`, equality can take all of the budget.
pub fn eql(budget: anytype, a: Value, b: Value) BudgetError(@TypeOf(budget))!bool {
    try budget.step(1);
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .null => return true,
        .bool => |x| return x == b.bool,
        .num => |n| {
            // `compare` reads both to the end.
            try budget.step(n.digits.len / 16 + b.num.digits.len / 16);
            const x = number_mod.split(n);
            const y = number_mod.split(b.num);
            if (number_mod.compareParts(x, y) != 0) return false;
            // Nobody knows whether these are equal, so no budget allows it. A
            // step has been taken, so this is more than any has left.
            if (x.saturated()) try budget.step(std.math.maxInt(u64));
            return true;
        },
        .str => |str| return eqlStr(budget, str, b.str),
        .arr => |items| {
            if (items.len != b.arr.len) return false;
            for (items, b.arr) |x, y| if (!try eql(budget, x, y)) return false;
            return true;
        },
        .obj => |obj| {
            if (obj.len != b.obj.len) return false;
            // Usually the names are in the same order, so that members with the
            // same position belong together.
            if (try sameNames(budget, obj, b.obj)) {
                for (obj, b.obj) |m, other| if (!try eql(budget, m.v, other.v)) return false;
                return true;
            }
            for (obj, 0..) |m, i| {
                // The second member with a name is compared to the second one with
                // that name. Every member of `b` is therefore compared to one.
                var before = try countMembers(budget, obj[0..i], m.k);
                for (b.obj, 0..) |other, j| {
                    if (j % 4 == 0) try budget.step(1);
                    if (!try eqlStr(budget, m.k, other.k)) continue;
                    if (before == 0) {
                        if (!try eql(budget, m.v, other.v)) return false;
                        break;
                    }
                    before -= 1;
                } else return false;
            }
            return true;
        },
    }
}

/// Whether two objects of the same size have the same names in the same order.
fn sameNames(budget: anytype, a: []const json.Member, b: []const json.Member) BudgetError(@TypeOf(budget))!bool {
    for (a, b, 0..) |m, other, i| {
        if (i % 4 == 0) try budget.step(1);
        if (!try eqlStr(budget, m.k, other.k)) return false;
    }
    return true;
}

fn eqlStr(budget: anytype, a: []const u8, b: []const u8) BudgetError(@TypeOf(budget))!bool {
    if (a.len != b.len) return false;
    try budget.step(a.len / 64);
    return std.mem.eql(u8, a, b);
}

fn countMembers(budget: anytype, obj: []const json.Member, key: []const u8) BudgetError(@TypeOf(budget))!usize {
    var count: usize = 0;
    for (obj, 0..) |m, i| {
        if (i % 4 == 0) try budget.step(1);
        if (try eqlStr(budget, m.k, key)) count += 1;
    }
    return count;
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

test "SONNY-8483: objects with repeated names" {
    const a = std.testing.allocator;
    const Unlimited = struct {
        pub fn step(_: *@This(), _: u64) error{}!void {}
    };
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "{\"role\":\"user\",\"admin\":false}", "{\"role\":\"user\",\"role\":\"user\"}", false },
        .{ "{\"a\":1,\"a\":1,\"b\":2}", "{\"a\":1,\"b\":2,\"b\":2}", false },
        .{ "{\"a\":1,\"a\":2}", "{\"a\":1,\"a\":2}", true },
        .{ "{\"a\":1,\"a\":2}", "{\"a\":2,\"a\":1}", false },
        .{ "{\"a\":1,\"a\":2}", "{\"a\":1,\"a\":1}", false },
        .{ "{\"a\":1,\"b\":3,\"a\":2}", "{\"b\":3,\"a\":1,\"a\":2}", true },
        .{ "{\"a\":1}", "{\"a\":1,\"a\":1}", false },
    }) |case| {
        const x_json, const y_json, const want = case;
        errdefer std.debug.print("{s}\n{s}\n", .{ x_json, y_json });
        var err = json.ParseError.init();
        var x = try json.parse(a, x_json, .{ .unique_keys = false }, &err);
        defer x.deinit();
        var y = try json.parse(a, y_json, .{ .unique_keys = false }, &err);
        defer y.deinit();
        for ([_][2]Value{ .{ x.root, y.root }, .{ y.root, x.root } }) |pair| {
            var budget: Unlimited = .{};
            try std.testing.expectEqual(want, try eql(&budget, pair[0], pair[1]));
            try std.testing.expectEqual(want, pair[0].eql(pair[1]));
        }
        var budget: Unlimited = .{};
        if (want) try std.testing.expectEqual(try hash(&budget, x.root), try hash(&budget, y.root));
    }
}
