// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Hash maps for strings that can come from the input.
//!
//! The hash of `std.StringHashMap` is the same in every process, so that a
//! document can be made of keys that all have the same one. Here it depends on
//! a random key.

const std = @import("std");
const json = @import("json.zig");

// fips-exempt: non-security — a keyed hash for hash maps, which protects no data.
const Hash = std.crypto.auth.siphash.SipHash64(1, 3);
const Key = [Hash.key_length]u8;

/// `std.StringHashMap` with a hash that differs from process to process.
pub fn Map(comptime V: type) type {
    return std.HashMap([]const u8, V, ProcessContext, std.hash_map.default_max_load_percentage);
}

/// `std.StringHashMapUnmanaged` with a hash that differs from process to process.
pub fn MapUnmanaged(comptime V: type) type {
    return std.HashMapUnmanaged([]const u8, V, ProcessContext, std.hash_map.default_max_load_percentage);
}

/// `MapUnmanaged` that keeps the order in which its keys were added. Wherever the
/// order can be seen from outside, it must not differ from process to process.
pub fn OrderedMap(comptime V: type) type {
    return std.ArrayHashMapUnmanaged([]const u8, V, struct {
        pub fn hash(_: @This(), str: []const u8) u32 {
            return @truncate((ProcessContext{}).hash(str));
        }

        pub fn eql(_: @This(), a: []const u8, b: []const u8, _: usize) bool {
            return std.mem.eql(u8, a, b);
        }
    }, true);
}

const ProcessContext = struct {
    var key: Key = undefined;
    var state: std.atomic.Value(enum(u8) { empty, writing, ready }) = .init(.empty);

    pub fn hash(_: ProcessContext, str: []const u8) u64 {
        if (state.load(.acquire) != .ready) init();
        return Hash.toInt(str, &key);
    }

    pub fn eql(_: ProcessContext, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    fn init() void {
        @branchHint(.cold);
        const new_key = randomKey();
        if (state.cmpxchgStrong(.empty, .writing, .acquire, .acquire) == null) {
            key = new_key;
            state.store(.ready, .release);
        }
        // Another thread may be about to finish.
        while (state.load(.acquire) != .ready) std.atomic.spinLoopHint();
    }
};

fn randomKey() Key {
    var key: Key = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&key);
    return key;
}

/// The keys of the objects of one document, to find those that occur twice in
/// an object.
pub const KeySet = struct {
    /// Set for the first large object
    context: ?Context = null,

    /// Objects up to this size are searched, which takes no memory.
    const max_search = 32;

    pub const Object = struct {
        map: ?std.HashMapUnmanaged([]const u8, void, Context, std.hash_map.default_max_load_percentage) = null,

        pub fn deinit(self: *Object, a: std.mem.Allocator) void {
            if (self.map) |*map| map.deinit(a);
        }

        /// Whether `key` is not among `members`, the members before it. Must be
        /// called for each of them.
        pub fn add(self: *Object, set: *KeySet, a: std.mem.Allocator, members: []const json.Member, key: []const u8) error{OutOfMemory}!bool {
            if (self.map) |*map| {
                const entry = try map.getOrPutContext(a, key, set.context.?);
                return !entry.found_existing;
            }
            for (members) |m| if (std.mem.eql(u8, m.k, key)) return false;
            if (members.len < max_search) return true;

            const context = set.context orelse Context{ .key = randomKey() };
            set.context = context;
            self.map = .empty;
            const map = &self.map.?;
            try map.ensureTotalCapacityContext(a, 2 * max_search, context);
            for (members) |m| map.putAssumeCapacityContext(m.k, {}, context);
            map.putAssumeCapacityContext(key, {}, context);
            return true;
        }
    };

    const Context = struct {
        key: Key,

        pub fn hash(self: Context, str: []const u8) u64 {
            return Hash.toInt(str, &self.key);
        }

        pub fn eql(_: Context, a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    };
};

test "SONNY-8483: the hash of a string depends on a random key" {
    const a: KeySet.Context = .{ .key = randomKey() };
    const b: KeySet.Context = .{ .key = randomKey() };
    try std.testing.expect(a.hash("key") != b.hash("key"));
    try std.testing.expect(a.hash("key") == a.hash("key"));
    try std.testing.expect(a.hash("key") != a.hash("kez"));
    const process: ProcessContext = .{};
    try std.testing.expect(process.hash("key") == process.hash("key"));
    try std.testing.expect(process.hash("key") != a.hash("key"));
    try std.testing.expect(process.hash("key") != std.hash_map.hashString("key"));
}

test "SONNY-8483: keys with the same standard hash have different ones here" {
    const keys = [_][]const u8{ "000000000001216400000001t?uYWI}Q", "000000000001216400000002t?uYWI}Q" };
    try std.testing.expectEqual(std.hash_map.hashString(keys[0]), std.hash_map.hashString(keys[1]));
    const process: ProcessContext = .{};
    try std.testing.expect(process.hash(keys[0]) != process.hash(keys[1]));
}

test "SONNY-8483: a key set finds the second of two equal keys" {
    const a = std.testing.allocator;
    var members: [100]json.Member = undefined;
    var names: [100][2]u8 = undefined;
    for (&members, &names, 0..) |*m, *name, i| {
        name.* = .{ 'a' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)) };
        m.* = .{ .k = name, .v = .null };
    }
    var set: KeySet = .{};
    // At `second` comes the key of the member `first`.
    for ([_]usize{ 1, 31, 32, 33, 34, 99 }) |second| for ([_]usize{ 0, second / 2, second - 1 }) |first| {
        var object: KeySet.Object = .{};
        defer object.deinit(a);
        for (0..second) |i| try std.testing.expect(try object.add(&set, a, members[0..i], members[i].k));
        try std.testing.expect(!try object.add(&set, a, members[0..second], members[first].k));
    };
}
