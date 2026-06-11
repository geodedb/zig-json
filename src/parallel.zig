// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Parallel JSON operations using thread-pool flat submission.
//!
//! Provides parallel processing for batch JSON operations like
//! JSONL parsing, batch validation, and batch unmarshaling.

const std = @import("std");
const tp = @import("thread_pool");

// ============================================================================
// Global Thread Pool
// ============================================================================

var global_pool: ?tp.ThreadPool = null;
var pool_mutex: tp.sync.Mutex = .{};

/// Error returned when the lazily-initialized global thread pool cannot be
/// created (e.g. allocation or OS thread-spawn failure). Callers must handle
/// this rather than aborting the host process (QUAL-0004).
pub const PoolError = error{PoolInitFailed};

/// Initialize a thread pool with the given allocator, mapping any underlying
/// `ThreadPool.init` failure to `PoolError.PoolInitFailed`.
///
/// Kept separate from `getPool` so the failure path is unit-testable with a
/// failing allocator without disturbing the process-global pool.
fn initPoolWith(allocator: std.mem.Allocator) PoolError!tp.ThreadPool {
    return tp.ThreadPool.init(allocator, .{}) catch error.PoolInitFailed;
}

/// Return the lazily-initialized process-global thread pool.
///
/// Returns `PoolError.PoolInitFailed` instead of `@panic`-ing when the pool
/// cannot be created, so library callers can degrade gracefully (the parallel
/// entry points fall back to sequential processing on this error).
pub fn getPool() PoolError!*tp.ThreadPool {
    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool == null) {
        global_pool = try initPoolWith(std.heap.page_allocator);
    }
    return &global_pool.?;
}

pub fn deinitPool() void {
    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool) |*pool| {
        pool.deinit();
        global_pool = null;
    }
}

// ============================================================================
// Parallel JSONL Line Processing
// ============================================================================

/// Result of parsing a single JSON line
pub const LineResult = struct {
    line_num: usize,
    success: bool,
    error_msg: ?[]const u8 = null,
};

const MAX_CHUNKS = 64;

/// Chunk context for parallel line processing
const LineChunk = struct {
    lines: []const []const u8,
    results: []LineResult,
    start_line: usize,
    process_fn: *const fn ([]const u8) bool,
};

fn lineChunkTask(ctx_ptr: *anyopaque, _: *tp.TaskContext) void {
    const chunk: *LineChunk = @ptrCast(@alignCast(ctx_ptr));
    for (chunk.lines, 0..) |line, i| {
        const success = chunk.process_fn(line);
        chunk.results[i] = .{ .line_num = chunk.start_line + i, .success = success };
    }
}

/// Process multiple JSON lines in parallel (for JSONL).
/// Returns number of successfully parsed lines.
pub fn parallelProcessLines(
    lines: []const []const u8,
    results: []LineResult,
    comptime processFn: fn ([]const u8) bool,
) usize {
    std.debug.assert(lines.len == results.len);

    const THRESHOLD = 16;
    if (lines.len < THRESHOLD) {
        var success_count: usize = 0;
        for (lines, 0..) |line, i| {
            const success = processFn(line);
            results[i] = .{ .line_num = i, .success = success };
            if (success) success_count += 1;
        }
        return success_count;
    }

    // Pool init failure must not crash the host: degrade to sequential.
    const pool = getPool() catch {
        var success_count: usize = 0;
        for (lines, 0..) |line, j| {
            const success = processFn(line);
            results[j] = .{ .line_num = j, .success = success };
            if (success) success_count += 1;
        }
        return success_count;
    };
    // Ceiling division so MAX_CHUNKS chunks always cover the WHOLE input; the
    // floor-division form silently dropped the trailing `len % MAX_CHUNKS`
    // entries (SEC-0016 / PERF-0007).
    const chunk_size = @max(THRESHOLD, (lines.len + MAX_CHUNKS - 1) / MAX_CHUNKS);

    // Wrap processFn in a type-erased function pointer
    const Wrapper = struct {
        fn call(line: []const u8) bool {
            return processFn(line);
        }
    };

    var chunks: [MAX_CHUNKS]LineChunk = undefined;
    var batch: [MAX_CHUNKS]tp.BatchTask = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < lines.len and n < MAX_CHUNKS) {
        // Last chunk extends to the end so no line is ever left unassigned,
        // even under integer-division remainders.
        const end = if (n == MAX_CHUNKS - 1) lines.len else @min(i + chunk_size, lines.len);
        chunks[n] = .{
            .lines = lines[i..end],
            .results = results[i..end],
            .start_line = i,
            .process_fn = &Wrapper.call,
        };
        batch[n] = .{ .task_fn = &lineChunkTask, .ctx = @ptrCast(&chunks[n]) };
        n += 1;
        i = end;
    }
    // Every entry must be covered by some chunk before we tally results.
    std.debug.assert(i == lines.len);

    var wg = pool.waitGroup();
    _ = pool.submitBatch(batch[0..n], .{ .wait_group = &wg }) catch {
        // Fallback: sequential
        var success_count: usize = 0;
        for (lines, 0..) |line, j| {
            const success = processFn(line);
            results[j] = .{ .line_num = j, .success = success };
            if (success) success_count += 1;
        }
        return success_count;
    };
    wg.wait();

    var success_count: usize = 0;
    for (results) |r| {
        if (r.success) success_count += 1;
    }
    return success_count;
}

// ============================================================================
// Parallel Array Element Processing
// ============================================================================

/// Context for parallel array processing
pub fn ArrayProcessContext(comptime T: type) type {
    return struct {
        elements: []const T,
        results: []bool,
    };
}

/// Chunk context for parallel array processing (type-erased)
const ArrayChunkBase = struct {
    results: []bool,
    run_fn: *const fn (ctx: *anyopaque) void,
};

fn arrayChunkTask(ctx_ptr: *anyopaque, _: *tp.TaskContext) void {
    const base: *ArrayChunkBase = @ptrCast(@alignCast(ctx_ptr));
    base.run_fn(ctx_ptr);
}

/// Process array elements in parallel with a predicate.
pub fn parallelArrayProcess(
    comptime T: type,
    elements: []const T,
    results: []bool,
    comptime predicate: fn (T) bool,
) usize {
    std.debug.assert(elements.len == results.len);

    const THRESHOLD = 32;
    if (elements.len < THRESHOLD) {
        var count: usize = 0;
        for (elements, 0..) |elem, i| {
            results[i] = predicate(elem);
            if (results[i]) count += 1;
        }
        return count;
    }

    const Chunk = struct {
        // base must be first so ptrCast in arrayChunkTask aligns correctly
        base: ArrayChunkBase,
        elements: []const T,
    };

    const ChunkRunner = struct {
        fn run(ctx_ptr: *anyopaque) void {
            const chunk: *Chunk = @ptrCast(@alignCast(ctx_ptr));
            for (chunk.elements, 0..) |elem, i| {
                chunk.base.results[i] = predicate(elem);
            }
        }
    };

    // Pool init failure must not crash the host: degrade to sequential.
    const pool = getPool() catch {
        var count: usize = 0;
        for (elements, 0..) |elem, j| {
            results[j] = predicate(elem);
            if (results[j]) count += 1;
        }
        return count;
    };
    // Ceiling division so all elements are covered (SEC-0016 / PERF-0007).
    const chunk_size = @max(THRESHOLD, (elements.len + MAX_CHUNKS - 1) / MAX_CHUNKS);

    var chunks: [MAX_CHUNKS]Chunk = undefined;
    var batch: [MAX_CHUNKS]tp.BatchTask = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < elements.len and n < MAX_CHUNKS) {
        const end = if (n == MAX_CHUNKS - 1) elements.len else @min(i + chunk_size, elements.len);
        chunks[n] = .{
            .base = .{ .results = results[i..end], .run_fn = &ChunkRunner.run },
            .elements = elements[i..end],
        };
        batch[n] = .{ .task_fn = &arrayChunkTask, .ctx = @ptrCast(&chunks[n]) };
        n += 1;
        i = end;
    }
    std.debug.assert(i == elements.len);

    var wg = pool.waitGroup();
    _ = pool.submitBatch(batch[0..n], .{ .wait_group = &wg }) catch {
        // Fallback: sequential
        var count: usize = 0;
        for (elements, 0..) |elem, j| {
            results[j] = predicate(elem);
            if (results[j]) count += 1;
        }
        return count;
    };
    wg.wait();

    var count: usize = 0;
    for (results) |r| {
        if (r) count += 1;
    }
    return count;
}

// ============================================================================
// Parallel Reduce for JSON Arrays
// ============================================================================

/// Chunk context for parallel sum
fn SumChunk(comptime T: type) type {
    return struct {
        data: []const T,
        partial: T,
    };
}

fn makeSumTask(comptime T: type) tp.TaskFn {
    return struct {
        fn run(ctx_ptr: *anyopaque, _: *tp.TaskContext) void {
            const chunk: *SumChunk(T) = @ptrCast(@alignCast(ctx_ptr));
            var sum: T = 0;
            for (chunk.data) |v| sum += v;
            chunk.partial = sum;
        }
    }.run;
}

/// Parallel reduce over numeric array
pub fn parallelSum(comptime T: type, data: []const T) T {
    const THRESHOLD = 1024;
    if (data.len < THRESHOLD) {
        var sum: T = 0;
        for (data) |v| sum += v;
        return sum;
    }

    // Pool init failure must not crash the host: degrade to sequential.
    const pool = getPool() catch {
        var sum: T = 0;
        for (data) |v| sum += v;
        return sum;
    };
    // Ceiling division so the whole array contributes to the total
    // (SEC-0016 / PERF-0007).
    const chunk_size = @max(THRESHOLD, (data.len + MAX_CHUNKS - 1) / MAX_CHUNKS);

    var chunks: [MAX_CHUNKS]SumChunk(T) = undefined;
    var batch: [MAX_CHUNKS]tp.BatchTask = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < data.len and n < MAX_CHUNKS) {
        const end = if (n == MAX_CHUNKS - 1) data.len else @min(i + chunk_size, data.len);
        chunks[n] = .{ .data = data[i..end], .partial = 0 };
        batch[n] = .{ .task_fn = makeSumTask(T), .ctx = @ptrCast(&chunks[n]) };
        n += 1;
        i = end;
    }
    std.debug.assert(i == data.len);

    var wg = pool.waitGroup();
    _ = pool.submitBatch(batch[0..n], .{ .wait_group = &wg }) catch {
        // Fallback: sequential
        var sum: T = 0;
        for (data) |v| sum += v;
        return sum;
    };
    wg.wait();

    var total: T = 0;
    for (chunks[0..n]) |chunk| total += chunk.partial;
    return total;
}

// ============================================================================
// Tests
// ============================================================================

test "parallel sum" {
    const data = [_]i64{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    const sum = parallelSum(i64, &data);
    try std.testing.expectEqual(@as(i64, 55), sum);
}

test "parallel array process" {
    const elements = [_]i32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    var results: [10]bool = undefined;

    const count = parallelArrayProcess(i32, &elements, &results, struct {
        fn isEven(x: i32) bool {
            return @mod(x, 2) == 0;
        }
    }.isEven);

    try std.testing.expectEqual(@as(usize, 5), count);
}

// ---------------------------------------------------------------------------
// SEC-0016 / PERF-0007: chunking must cover the whole input (no dropped tail,
// no uninitialized result reads).
// ---------------------------------------------------------------------------

test "parallelProcessLines covers entire input incl. tail (SEC-0016)" {
    const allocator = std.testing.allocator;

    // 2000 is not a multiple of MAX_CHUNKS (64): 2000 % 64 == 16, so the old
    // floor-division chunking dropped the last 16 lines.
    const N = 2000;
    const lines = try allocator.alloc([]const u8, N);
    defer allocator.free(lines);
    const results = try allocator.alloc(LineResult, N);
    defer allocator.free(results);

    // The LAST 16 lines are INVALID JSON; the rest are valid. If the tail is
    // dropped, the validator will wrongly report all-success.
    const expected_valid = N - 16;
    for (lines, 0..) |*l, idx| {
        l.* = if (idx < expected_valid) "true" else "x"; // "x" -> invalid
    }

    // Pre-fill results with a sentinel so an unwritten slot is detectable:
    // success=true (would mask a failure) and an out-of-range line_num.
    for (results) |*r| {
        r.* = .{ .line_num = std.math.maxInt(usize), .success = true };
    }

    const valid = parallelProcessLines(lines, results, struct {
        fn isValidTrue(line: []const u8) bool {
            return std.mem.eql(u8, line, "true");
        }
    }.isValidTrue);

    // The tail's invalidity must be reported (proves tail isn't dropped).
    try std.testing.expectEqual(@as(usize, expected_valid), valid);

    // Every result slot must have been written (no leftover sentinel), and
    // each line's recorded success must match its actual validity.
    for (results, 0..) |r, idx| {
        try std.testing.expectEqual(idx, r.line_num); // overwritten, in order
        const should = idx < expected_valid;
        try std.testing.expectEqual(should, r.success);
    }
}

test "parallelArrayProcess covers entire input incl. tail (SEC-0016)" {
    const allocator = std.testing.allocator;

    const N = 2000; // 2000 % 64 == 16 -> tail previously dropped
    const elements = try allocator.alloc(i64, N);
    defer allocator.free(elements);
    const results = try allocator.alloc(bool, N);
    defer allocator.free(results);

    var expected_even: usize = 0;
    for (elements, 0..) |*e, idx| {
        e.* = @intCast(idx);
        if (@mod(e.*, 2) == 0) expected_even += 1;
    }
    // Sentinel: pre-fill the inverse of the true answer so a dropped/unwritten
    // tail is detectable per slot.
    for (results, 0..) |*r, idx| {
        r.* = @mod(@as(i64, @intCast(idx)), 2) != 0;
    }

    const count = parallelArrayProcess(i64, elements, results, struct {
        fn isEven(x: i64) bool {
            return @mod(x, 2) == 0;
        }
    }.isEven);

    try std.testing.expectEqual(expected_even, count);
    for (results, 0..) |r, idx| {
        try std.testing.expectEqual(@mod(@as(i64, @intCast(idx)), 2) == 0, r);
    }
}

test "parallelSum covers entire input incl. tail (SEC-0016)" {
    const allocator = std.testing.allocator;

    const N = 2000; // 2000 % 64 == 16 -> tail previously dropped from total
    const data = try allocator.alloc(i64, N);
    defer allocator.free(data);

    var seq_sum: i64 = 0;
    for (data, 0..) |*d, idx| {
        d.* = @intCast(idx + 1);
        seq_sum += d.*;
    }

    const total = parallelSum(i64, data);
    try std.testing.expectEqual(seq_sum, total);
}

// ---------------------------------------------------------------------------
// QUAL-0004: pool init failure must return an error, not @panic.
// ---------------------------------------------------------------------------

test "pool init failure returns error not panic (QUAL-0004)" {
    // A failing allocator forces ThreadPool.init to fail; the init path must
    // surface that as an error the caller can handle, never @panic.
    const result = initPoolWith(std.testing.failing_allocator);
    try std.testing.expectError(error.PoolInitFailed, result);
}
