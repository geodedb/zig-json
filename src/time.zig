// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Time and Duration Types for JSON
//!
//! Provides wrapper types for common time representations in JSON:
//! - Timestamp: RFC 3339 formatted strings
//! - UnixTimestamp: Unix seconds as numbers
//! - UnixTimestampMs: Unix milliseconds as numbers
//! - Duration: ISO 8601 duration strings
//!
//! All types implement custom jsonMarshal and jsonUnmarshal methods.

const std = @import("std");
const json = @import("json.zig");
const value_mod = @import("value.zig");

const Value = json.Value;

/// RFC 3339 timestamp
/// Marshals to/from ISO 8601 / RFC 3339 strings like "2024-01-15T10:30:00Z"
pub const Timestamp = struct {
    /// Nanoseconds since Unix epoch (1970-01-01T00:00:00Z)
    nanos: i128,

    /// Create from Unix seconds
    pub fn fromUnix(seconds: i64) Timestamp {
        return .{ .nanos = @as(i128, seconds) * std.time.ns_per_s };
    }

    /// Create from Unix milliseconds
    pub fn fromUnixMs(ms: i64) Timestamp {
        return .{ .nanos = @as(i128, ms) * std.time.ns_per_ms };
    }

    /// Create from Unix nanoseconds
    pub fn fromUnixNs(nanos: i128) Timestamp {
        return .{ .nanos = nanos };
    }

    /// Get Unix seconds
    pub fn toUnix(self: Timestamp) i64 {
        return std.math.lossyCast(i64, @divFloor(self.nanos, std.time.ns_per_s));
    }

    /// Get Unix milliseconds
    pub fn toUnixMs(self: Timestamp) i64 {
        return std.math.lossyCast(i64, @divFloor(self.nanos, std.time.ns_per_ms));
    }

    /// The first and the last second that RFC 3339 can express.
    const min_seconds: i128 = -62_167_219_200; // 0000-01-01T00:00:00Z
    const max_seconds: i128 = 253_402_300_799; // 9999-12-31T23:59:59Z

    fn isExpressible(self: Timestamp) bool {
        const seconds = @divFloor(self.nanos, std.time.ns_per_s);
        return seconds >= min_seconds and seconds <= max_seconds;
    }

    /// Parse from RFC 3339 string: YYYY-MM-DDTHH:MM:SS, an optional fraction,
    /// and Z or an offset. Digits after the ninth of the fraction are ignored.
    /// The instant must lie in the years 0000 to 9999 of UTC.
    pub fn fromRfc3339(s: []const u8) !Timestamp {
        if (s.len < 20) return error.InvalidFormat;
        if (s[4] != '-' or s[7] != '-' or s[13] != ':' or s[16] != ':') return error.InvalidFormat;
        if (s[10] != 'T' and s[10] != 't' and s[10] != ' ') return error.InvalidFormat;

        const year = try parseDigits(s[0..4]);
        const month = try parseDigits(s[5..7]);
        const day = try parseDigits(s[8..10]);
        const hour = try parseDigits(s[11..13]);
        const minute = try parseDigits(s[14..16]);
        const second = try parseDigits(s[17..19]);
        try checkDate(year, month, day);
        if (hour > 23 or minute > 59) return error.InvalidFormat;
        if (second > 60) return error.InvalidFormat; // Allow leap second

        var pos: usize = 19;
        var frac_nanos: u32 = 0;
        if (s[pos] == '.') {
            pos += 1;
            const start = pos;
            var unit: u32 = 100_000_000;
            while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {
                frac_nanos += (s[pos] - '0') * unit;
                unit /= 10;
            }
            if (pos == start) return error.InvalidFormat;
        }

        const ts: Timestamp = .{
            .nanos = (secondsOf(year, month, day, hour, minute, second) - try parseOffset(s[pos..])) *
                std.time.ns_per_s + frac_nanos,
        };
        if (!ts.isExpressible()) return error.InvalidFormat;
        return ts;
    }

    /// Format as RFC 3339 string.
    /// Fails with `TimestampOutOfRange` outside the years 0000 to 9999.
    pub fn toRfc3339(self: Timestamp, allocator: std.mem.Allocator) ![]u8 {
        if (!self.isExpressible()) return error.TimestampOutOfRange;
        const secs = self.toUnix();
        const nanos: u32 = @intCast(@mod(self.nanos, std.time.ns_per_s));

        // Convert to calendar date
        const days_since_epoch: i64 = @divFloor(secs, 86400);
        const secs_of_day: u32 = @intCast(@mod(secs, 86400));

        const date = daysToDate(days_since_epoch);
        const hour = secs_of_day / 3600;
        const minute = (secs_of_day % 3600) / 60;
        const second = secs_of_day % 60;

        if (nanos == 0) {
            // Cast year to unsigned for proper formatting (no sign prefix)
            const year_u: u32 = @intCast(date.year);
            return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
                year_u, date.month, date.day, hour, minute, second,
            });
        } else {
            // Include fractional seconds, trimming trailing zeros
            var buf: [9]u8 = undefined;
            const padded = std.fmt.bufPrint(&buf, "{d:0>9}", .{nanos}) catch unreachable;
            const frac = std.mem.trimEnd(u8, padded, "0");
            const year_u: u32 = @intCast(date.year);
            return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{s}Z", .{
                year_u, date.month, date.day, hour, minute, second, frac,
            });
        }
    }

    /// Custom JSON marshaler - outputs RFC 3339 string
    pub fn jsonMarshal(self: Timestamp, allocator: std.mem.Allocator) !Value {
        const s = try self.toRfc3339(allocator);
        return .{ .str = s };
    }

    /// Custom JSON unmarshaler - parses RFC 3339 string or Unix timestamp
    pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !Timestamp {
        _ = allocator;
        if (value == .str) {
            return Timestamp.fromRfc3339(value.str);
        } else if (value == .num) {
            // Support numeric Unix timestamps
            const secs = std.fmt.parseInt(i64, value.num.lexeme, 10) catch return error.InvalidFormat;
            const ts = Timestamp.fromUnix(secs);
            return if (ts.isExpressible()) ts else error.InvalidFormat;
        }
        return error.TypeMismatch;
    }
};

/// Unix timestamp (seconds) wrapper
/// Marshals to/from numbers representing seconds since Unix epoch
pub const UnixTimestamp = struct {
    seconds: i64,

    /// Create from Timestamp
    pub fn fromTimestamp(ts: Timestamp) UnixTimestamp {
        return .{ .seconds = ts.toUnix() };
    }

    /// Convert to Timestamp
    pub fn toTimestamp(self: UnixTimestamp) Timestamp {
        return Timestamp.fromUnix(self.seconds);
    }

    /// Custom JSON marshaler - outputs number
    pub fn jsonMarshal(self: UnixTimestamp, allocator: std.mem.Allocator) !Value {
        var buf: [32]u8 = undefined;
        const lexeme = std.fmt.bufPrint(&buf, "{d}", .{self.seconds}) catch unreachable;
        return value_mod.number(allocator, lexeme);
    }

    /// Custom JSON unmarshaler - parses number
    pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !UnixTimestamp {
        _ = allocator;
        if (value != .num) return error.TypeMismatch;
        const secs = std.fmt.parseInt(i64, value.num.lexeme, 10) catch return error.InvalidFormat;
        return .{ .seconds = secs };
    }
};

/// Unix timestamp (milliseconds) wrapper
/// Marshals to/from numbers representing milliseconds since Unix epoch
pub const UnixTimestampMs = struct {
    milliseconds: i64,

    /// Create from Timestamp
    pub fn fromTimestamp(ts: Timestamp) UnixTimestampMs {
        return .{ .milliseconds = ts.toUnixMs() };
    }

    /// Convert to Timestamp
    pub fn toTimestamp(self: UnixTimestampMs) Timestamp {
        return Timestamp.fromUnixMs(self.milliseconds);
    }

    /// Custom JSON marshaler - outputs number
    pub fn jsonMarshal(self: UnixTimestampMs, allocator: std.mem.Allocator) !Value {
        var buf: [32]u8 = undefined;
        const lexeme = std.fmt.bufPrint(&buf, "{d}", .{self.milliseconds}) catch unreachable;
        return value_mod.number(allocator, lexeme);
    }

    /// Custom JSON unmarshaler - parses number
    pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !UnixTimestampMs {
        _ = allocator;
        if (value != .num) return error.TypeMismatch;
        const ms = std.fmt.parseInt(i64, value.num.lexeme, 10) catch return error.InvalidFormat;
        return .{ .milliseconds = ms };
    }
};

/// ISO 8601 duration
/// Marshals to/from strings like "PT2H30M" (2 hours 30 minutes)
pub const Duration = struct {
    /// Duration in nanoseconds
    nanos: i128,

    /// Create from nanoseconds
    pub fn fromNanos(nanos: i128) Duration {
        return .{ .nanos = nanos };
    }

    /// Create from seconds
    pub fn fromSeconds(seconds: i64) Duration {
        return .{ .nanos = @as(i128, seconds) * std.time.ns_per_s };
    }

    /// Create from milliseconds
    pub fn fromMs(ms: i64) Duration {
        return .{ .nanos = @as(i128, ms) * std.time.ns_per_ms };
    }

    /// Get total seconds
    pub fn toSeconds(self: Duration) i64 {
        return std.math.lossyCast(i64, @divFloor(self.nanos, std.time.ns_per_s));
    }

    /// Get total milliseconds
    pub fn toMs(self: Duration) i64 {
        return std.math.lossyCast(i64, @divFloor(self.nanos, std.time.ns_per_ms));
    }

    /// Parse from ISO 8601 duration string (e.g., "P1DT2H30M15S").
    /// A minus sign before it negates the duration, like in `toIso8601`.
    pub fn fromIso8601(text: []const u8) !Duration {
        const negative = std.mem.startsWith(u8, text, "-");
        const s = if (negative) text[1..] else text;
        if (s.len == 0 or s[0] != 'P') return error.InvalidFormat;

        var total_nanos: i128 = 0;
        var pos: usize = 1;
        var in_time_part = false;

        while (pos < s.len) {
            if (s[pos] == 'T') {
                in_time_part = true;
                pos += 1;
                continue;
            }

            // Parse number. Bound the component length: an i128 nanosecond
            // count tops out well under 40 significant digits, so any longer
            // run is necessarily out of range (and a long digit run can parse
            // to f64 `inf`, which would make @intFromFloat panic / be UB).
            const num_start = pos;
            var has_fraction = false;
            while (pos < s.len and ((s[pos] >= '0' and s[pos] <= '9') or s[pos] == '.')) {
                if (s[pos] == '.') has_fraction = true;
                pos += 1;
            }

            if (pos == num_start or pos >= s.len) return error.InvalidFormat;

            // The largest field multiplier is years (~3.15e16 ns), so even a
            // single component cannot legitimately exceed ~22 integer digits
            // before overflowing i128. Cap the component at 40 chars to reject
            // pathological input up front (covers digits, one '.', fraction).
            if (pos - num_start > 40) return error.InvalidFormat;

            const designator = s[pos];
            pos += 1;

            const value: f64 = std.fmt.parseFloat(f64, s[num_start .. pos - 1]) catch return error.InvalidFormat;
            if (!std.math.isFinite(value) or value < 0) return error.InvalidFormat;

            const multiplier: i128 = switch (designator) {
                'Y' => 365 * 24 * 60 * 60 * std.time.ns_per_s, // Approximate year
                'M' => if (in_time_part) 60 * std.time.ns_per_s else 30 * 24 * 60 * 60 * std.time.ns_per_s, // Minutes or months
                'W' => 7 * 24 * 60 * 60 * std.time.ns_per_s,
                'D' => 24 * 60 * 60 * std.time.ns_per_s,
                'H' => 60 * 60 * std.time.ns_per_s,
                'S' => std.time.ns_per_s,
                else => return error.InvalidFormat,
            };

            // Compute the component contribution as a float, then range-check
            // before @intFromFloat so a non-finite or out-of-i128 product is a
            // parse error rather than a panic/UB.
            const contribution = @as(f64, @floatFromInt(multiplier)) * value;
            if (!std.math.isFinite(contribution)) return error.InvalidFormat;
            // i128 magnitude bound. @intFromFloat truncates toward zero and
            // panics if the result is out of range, so reject anything that is
            // not strictly below 2^127. (2^127 is exactly representable in f64;
            // 2^127 - 1 is not and rounds up to 2^127, so compare against 2^127.)
            const two_pow_127: f64 = 170141183460469231731687303715884105728.0; // 2^127
            if (contribution >= two_pow_127) return error.InvalidFormat;
            const component_nanos: i128 = @intFromFloat(contribution);

            // Checked accumulation: overflow is a parse error, not a panic.
            total_nanos = std.math.add(i128, total_nanos, component_nanos) catch
                return error.InvalidFormat;
        }

        return .{ .nanos = if (negative) -total_nanos else total_nanos };
    }

    /// Format as ISO 8601 duration string
    pub fn toIso8601(self: Duration, allocator: std.mem.Allocator) ![]u8 {
        const abs_nanos: u128 = @abs(self.nanos);
        const neg = self.nanos < 0;

        // A large duration can exceed u64 after dividing by ns_per_s.
        const total_secs: u128 = abs_nanos / std.time.ns_per_s;
        const rem_nanos: u32 = @intCast(abs_nanos % std.time.ns_per_s);

        const days = total_secs / 86400;
        const hours = (total_secs % 86400) / 3600;
        const minutes = (total_secs % 3600) / 60;
        const seconds = total_secs % 60;

        var buf: [64]u8 = undefined;
        var len: usize = 0;

        if (neg) {
            buf[len] = '-';
            len += 1;
        }
        buf[len] = 'P';
        len += 1;

        if (days > 0) {
            const written = std.fmt.bufPrint(buf[len..], "{d}D", .{days}) catch unreachable;
            len += written.len;
        }

        if (hours > 0 or minutes > 0 or seconds > 0 or rem_nanos > 0) {
            buf[len] = 'T';
            len += 1;

            if (hours > 0) {
                const written = std.fmt.bufPrint(buf[len..], "{d}H", .{hours}) catch unreachable;
                len += written.len;
            }
            if (minutes > 0) {
                const written = std.fmt.bufPrint(buf[len..], "{d}M", .{minutes}) catch unreachable;
                len += written.len;
            }
            if (seconds > 0 or rem_nanos > 0) {
                if (rem_nanos > 0) {
                    const written = std.fmt.bufPrint(buf[len..], "{d}.{d:0>9}S", .{ seconds, rem_nanos }) catch unreachable;
                    // Trim trailing zeros
                    var end = len + written.len - 1;
                    while (end > len and buf[end - 1] == '0') {
                        end -= 1;
                    }
                    buf[end] = 'S';
                    len = end + 1;
                } else {
                    const written = std.fmt.bufPrint(buf[len..], "{d}S", .{seconds}) catch unreachable;
                    len += written.len;
                }
            }
        }

        if (len == 1 or (len == 2 and neg)) {
            // Empty duration - output PT0S
            buf[len] = 'T';
            buf[len + 1] = '0';
            buf[len + 2] = 'S';
            len += 3;
        }

        return allocator.dupe(u8, buf[0..len]);
    }

    /// Custom JSON marshaler - outputs ISO 8601 string
    pub fn jsonMarshal(self: Duration, allocator: std.mem.Allocator) !Value {
        const s = try self.toIso8601(allocator);
        return .{ .str = s };
    }

    /// Custom JSON unmarshaler - parses ISO 8601 string or number (seconds)
    pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !Duration {
        _ = allocator;
        if (value == .str) {
            return Duration.fromIso8601(value.str);
        } else if (value == .num) {
            // Support numeric seconds
            const secs = std.fmt.parseInt(i64, value.num.lexeme, 10) catch return error.InvalidFormat;
            return Duration.fromSeconds(secs);
        }
        return error.TypeMismatch;
    }
};

// ============================================================================
// Date calculation helpers
// ============================================================================

const DateComponents = struct {
    year: i32,
    month: u8,
    day: u8,
};

/// The value of a field that consists of digits only.
fn parseDigits(text: []const u8) error{InvalidFormat}!u32 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidFormat;
    return std.fmt.parseInt(u32, text, 10) catch error.InvalidFormat;
}

fn checkDate(year: u32, month: u32, day: u32) error{InvalidFormat}!void {
    if (year > 9999 or month < 1 or month > 12) return error.InvalidFormat;
    if (day < 1 or day > daysInMonth(@intCast(year), @intCast(month))) return error.InvalidFormat;
}

/// Seconds since the epoch, for a date that `checkDate` accepts.
fn secondsOf(year: u32, month: u32, day: u32, hour: u32, minute: u32, second: u32) i128 {
    const days = daysFromEpoch(@intCast(year), @intCast(month), @intCast(day));
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

/// Seconds east of UTC for "Z" or "+hh:mm".
fn parseOffset(text: []const u8) error{InvalidFormat}!i64 {
    if (std.ascii.eqlIgnoreCase(text, "Z")) return 0;
    if (text.len != 6 or text[3] != ':' or (text[0] != '+' and text[0] != '-')) return error.InvalidFormat;
    const hour = try parseDigits(text[1..3]);
    const minute = try parseDigits(text[4..6]);
    if (hour > 23 or minute > 59) return error.InvalidFormat;
    const seconds = @as(i64, hour) * 3600 + @as(i64, minute) * 60;
    return if (text[0] == '-') -seconds else seconds;
}

fn isLeapYear(year: i32) bool {
    const y = if (year >= 0) @as(u32, @intCast(year)) else @as(u32, @intCast(-year));
    return (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
}

fn daysInMonth(year: i32, month: u8) u8 {
    const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month == 2 and isLeapYear(year)) return 29;
    return days[month - 1];
}

/// Days from 1970-01-01 to the given proleptic Gregorian date.
///
/// O(1) implementation of Howard Hinnant's `days_from_civil`
/// (http://howardhinnant.github.io/date_algorithms.html#days_from_civil).
/// Exactly equivalent to the previous per-year counting loop for all dates the
/// loop accepted (verified by the "date helpers O(1) equivalence" test below).
fn daysFromEpoch(year: i32, month: u8, day: u8) i64 {
    const m: i64 = month;
    const d: i64 = day;
    // Shift the year so that the leap day falls at the end of the era.
    const y: i64 = @as(i64, year) - @intFromBool(m <= 2);
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400; // [0, 399]
    const doy: i64 = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1; // [0, 365]
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy; // [0, 146096]
    return era * 146097 + doe - 719468;
}

/// Proleptic Gregorian date for a count of days since 1970-01-01.
///
/// O(1) implementation of Howard Hinnant's `civil_from_days`
/// (http://howardhinnant.github.io/date_algorithms.html#civil_from_days).
/// Exactly equivalent to the previous per-year/per-month counting loop
/// (verified by the "date helpers O(1) equivalence" test below).
fn daysToDate(days_since_epoch: i64) DateComponents {
    const z: i64 = days_since_epoch + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097; // [0, 146096]
    const yoe: i64 = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365); // [0, 399]
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100)); // [0, 365]
    const mp: i64 = @divTrunc(5 * doy + 2, 153); // [0, 11]
    const d: i64 = doy - @divTrunc(153 * mp + 2, 5) + 1; // [1, 31]
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else -9); // [1, 12]
    return .{
        .year = @intCast(y + @intFromBool(m <= 2)),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

// ============================================================================
// Date helper reference implementations (test-only)
//
// The previous O(years) per-year/per-month counting loops, kept verbatim as a
// reference oracle to prove the O(1) Hinnant replacements (PERF-012) are
// exactly equivalent across a wide date range.
// ============================================================================

fn daysFromEpochRef(year: i32, month: u8, day: u8) i64 {
    var total_days: i64 = 0;
    if (year >= 1970) {
        var y: i32 = 1970;
        while (y < year) : (y += 1) {
            total_days += if (isLeapYear(y)) 366 else 365;
        }
    } else {
        var y: i32 = 1969;
        while (y >= year) : (y -= 1) {
            total_days -= if (isLeapYear(y)) 366 else 365;
        }
    }
    var m: u8 = 1;
    while (m < month) : (m += 1) {
        total_days += daysInMonth(year, m);
    }
    total_days += day - 1;
    return total_days;
}

fn daysToDateRef(days_since_epoch: i64) DateComponents {
    var remaining_days = days_since_epoch;
    var year: i32 = 1970;
    if (remaining_days >= 0) {
        while (true) {
            const days_in_year: i64 = if (isLeapYear(year)) 366 else 365;
            if (remaining_days < days_in_year) break;
            remaining_days -= days_in_year;
            year += 1;
        }
    } else {
        while (remaining_days < 0) {
            year -= 1;
            remaining_days += if (isLeapYear(year)) 366 else 365;
        }
    }
    var month: u8 = 1;
    while (month <= 12) {
        const days_in_month: i64 = daysInMonth(year, month);
        if (remaining_days < days_in_month) break;
        remaining_days -= days_in_month;
        month += 1;
    }
    return .{
        .year = year,
        .month = month,
        .day = @intCast(remaining_days + 1),
    };
}

// PERF-012: the O(1) helpers must match the reference loops exactly for every
// date the loops accept. Sweep every day of every month across a wide year
// range spanning pre-1970, the epoch, leap centuries, and far-future dates.
test "date helpers O(1) equivalence with reference loops" {
    var year: i32 = 1600;
    while (year <= 2400) : (year += 1) {
        var month: u8 = 1;
        while (month <= 12) : (month += 1) {
            const dim = daysInMonth(year, month);
            var day: u8 = 1;
            while (day <= dim) : (day += 1) {
                const ref_days = daysFromEpochRef(year, month, day);
                const new_days = daysFromEpoch(year, month, day);
                try std.testing.expectEqual(ref_days, new_days);

                // daysToDate must invert daysFromEpoch and match the reference.
                const ref_date = daysToDateRef(ref_days);
                const new_date = daysToDate(new_days);
                try std.testing.expectEqual(ref_date.year, new_date.year);
                try std.testing.expectEqual(ref_date.month, new_date.month);
                try std.testing.expectEqual(ref_date.day, new_date.day);
                try std.testing.expectEqual(year, new_date.year);
                try std.testing.expectEqual(month, new_date.month);
                try std.testing.expectEqual(day, new_date.day);
            }
        }
    }
}

// PERF-012: explicit landmark dates.
test "daysFromEpoch landmark dates" {
    // Epoch.
    try std.testing.expectEqual(@as(i64, 0), daysFromEpoch(1970, 1, 1));
    // Leap day 2000-02-29 (year 2000 is a leap year).
    try std.testing.expectEqual(daysFromEpochRef(2000, 2, 29), daysFromEpoch(2000, 2, 29));
    // Year 2400 (a leap year under proleptic Gregorian rules).
    try std.testing.expectEqual(daysFromEpochRef(2400, 1, 1), daysFromEpoch(2400, 1, 1));
    // Pre-1970 dates.
    try std.testing.expectEqual(@as(i64, -1), daysFromEpoch(1969, 12, 31));
    try std.testing.expectEqual(daysFromEpochRef(1900, 1, 1), daysFromEpoch(1900, 1, 1));
}

// PERF-012: round-trip date -> days -> date for several landmark dates.
test "daysToDate round-trip landmark dates" {
    const cases = [_]DateComponents{
        .{ .year = 1970, .month = 1, .day = 1 },
        .{ .year = 2000, .month = 2, .day = 29 },
        .{ .year = 2400, .month = 12, .day = 31 },
        .{ .year = 1969, .month = 12, .day = 31 },
        .{ .year = 1900, .month = 1, .day = 1 },
        .{ .year = 2024, .month = 1, .day = 15 },
    };
    for (cases) |c| {
        const days = daysFromEpoch(c.year, c.month, c.day);
        const back = daysToDate(days);
        try std.testing.expectEqual(c.year, back.year);
        try std.testing.expectEqual(c.month, back.month);
        try std.testing.expectEqual(c.day, back.day);
    }
}

// ============================================================================
// Tests
// ============================================================================

test "Timestamp from/to Unix" {
    const ts = Timestamp.fromUnix(1705318200);
    try std.testing.expectEqual(@as(i64, 1705318200), ts.toUnix());
}

test "Timestamp from/to UnixMs" {
    const ts = Timestamp.fromUnixMs(1705318200123);
    try std.testing.expectEqual(@as(i64, 1705318200123), ts.toUnixMs());
}

test "Timestamp parse RFC 3339" {
    const ts = try Timestamp.fromRfc3339("2024-01-15T10:30:00Z");
    // 19737 days * 86400 + 10*3600 + 30*60 = 1705314600
    try std.testing.expectEqual(@as(i64, 1705314600), ts.toUnix());
}

test "Timestamp parse RFC 3339 with offset" {
    const ts = try Timestamp.fromRfc3339("2024-01-15T10:30:00+01:00");
    // Should be 1 hour earlier in UTC: 1705314600 - 3600 = 1705311000
    try std.testing.expectEqual(@as(i64, 1705311000), ts.toUnix());
}

test "Timestamp format RFC 3339" {
    const ts = Timestamp.fromUnix(1705314600);
    const s = try ts.toRfc3339(std.testing.allocator);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("2024-01-15T10:30:00Z", s);
}

test "Duration parse ISO 8601" {
    const d1 = try Duration.fromIso8601("PT2H30M");
    try std.testing.expectEqual(@as(i64, 2 * 3600 + 30 * 60), d1.toSeconds());

    const d2 = try Duration.fromIso8601("P1D");
    try std.testing.expectEqual(@as(i64, 86400), d2.toSeconds());

    const d3 = try Duration.fromIso8601("PT15S");
    try std.testing.expectEqual(@as(i64, 15), d3.toSeconds());
}

test "Duration format ISO 8601" {
    const d = Duration.fromSeconds(2 * 3600 + 30 * 60 + 15);
    const s = try d.toIso8601(std.testing.allocator);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("PT2H30M15S", s);
}

// ASR-006: An over-long numeric component must not panic via @intFromFloat(inf).
// A 350-digit run parses to f64 `inf`; @intFromFloat(inf) is out-of-range ->
// panic (Debug/ReleaseSafe) / UB (ReleaseFast). It must return a parse error.
test "Duration ISO 8601 over-long numeric component returns error (no crash)" {
    const long = "P" ++ ("9" ** 350) ++ "Y";
    try std.testing.expectError(error.InvalidFormat, Duration.fromIso8601(long));
}

// ASR-006: A finite-but-huge component that would overflow i128 nanos must
// return an error rather than panic on overflow / out-of-range @intFromFloat.
test "Duration ISO 8601 overflowing nanos returns error (no crash)" {
    // 1e30 years * ns/year vastly exceeds i128; value parses finite but the
    // nanosecond product is out of range.
    const huge = "P" ++ ("9" ** 30) ++ "Y";
    try std.testing.expectError(error.InvalidFormat, Duration.fromIso8601(huge));
}

// ASR-006: accumulation overflow across multiple in-range components must also
// be detected (checked arithmetic), not wrap or panic.
test "Duration ISO 8601 accumulation overflow returns error" {
    // Two large day counts whose nanos each fit but whose sum overflows i128.
    const s = "P9000000000000000000000000000000DT9000000000000000000000000000000H";
    try std.testing.expectError(error.InvalidFormat, Duration.fromIso8601(s));
}

// ASR-006: a finite seconds value whose nanosecond product lands at/above
// 2^127 must error (guards the @intFromFloat truncation boundary, where f64
// rounding can push 2^127 - 1 up to exactly 2^127 and panic).
test "Duration ISO 8601 seconds at i128 boundary returns error" {
    // 2^127 ns is ~1.7e29 seconds; request well above that.
    const s = "PT" ++ ("9" ** 30) ++ "S";
    try std.testing.expectError(error.InvalidFormat, Duration.fromIso8601(s));
}

// QUAL-022 guard: toIso8601 formats untrusted-derived durations into a fixed
// 64-byte buffer with `catch unreachable`. Confirm the largest in-range
// durations (from i64 seconds and from a near-2^127 ISO parse) stay within the
// buffer, so those `catch unreachable` paths are unreachable in practice.
test "Duration toIso8601 large durations fit fixed buffer" {
    const a = std.testing.allocator;

    const dmax = Duration.fromSeconds(std.math.maxInt(i64));
    const smax = try dmax.toIso8601(a);
    defer a.free(smax);
    try std.testing.expect(smax.len < 64);

    const dmin = Duration.fromSeconds(std.math.minInt(i64));
    const smin = try dmin.toIso8601(a);
    defer a.free(smin);
    try std.testing.expect(smin.len < 64);

    // ~1e22 days, well within the bounded fromIso8601 range.
    const dbig = try Duration.fromIso8601("P9999999999999999999999D");
    const sbig = try dbig.toIso8601(a);
    defer a.free(sbig);
    try std.testing.expect(sbig.len < 64);
}

// ASR-006 regression: valid durations still parse exactly.
test "Duration ISO 8601 valid inputs unchanged" {
    const ns_per_s = std.time.ns_per_s;
    try std.testing.expectEqual(
        @as(i128, 365 * 24 * 60 * 60 * ns_per_s),
        (try Duration.fromIso8601("P1Y")).nanos,
    );
    try std.testing.expectEqual(
        @as(i128, (60 * 60 + 30 * 60) * ns_per_s),
        (try Duration.fromIso8601("PT1H30M")).nanos,
    );
    // P1DT2H3M4.5S
    const expected: i128 = (24 * 60 * 60 + 2 * 60 * 60 + 3 * 60 + 4) * ns_per_s + (ns_per_s / 2);
    try std.testing.expectEqual(expected, (try Duration.fromIso8601("P1DT2H3M4.5S")).nanos);
    // Months and weeks
    try std.testing.expectEqual(
        @as(i128, 30 * 24 * 60 * 60 * ns_per_s),
        (try Duration.fromIso8601("P1M")).nanos,
    );
    try std.testing.expectEqual(
        @as(i128, 7 * 24 * 60 * 60 * ns_per_s),
        (try Duration.fromIso8601("P1W")).nanos,
    );
    try std.testing.expectEqual(@as(i64, 15), (try Duration.fromIso8601("PT15S")).toSeconds());
}

test "UnixTimestamp marshal" {
    const ts = UnixTimestamp{ .seconds = 1705318200 };
    const v = try ts.jsonMarshal(std.testing.allocator);
    defer value_mod.free(std.testing.allocator, v);
    try std.testing.expectEqualStrings("1705318200", v.num.lexeme);
}

// ============================================================================
// Custom Format Timestamps
// ============================================================================

/// Format specifiers for custom timestamp formatting
/// Supports strftime-like format codes:
/// - %Y: 4-digit year (e.g., 2024)
/// - %y: 2-digit year (e.g., 24)
/// - %m: 2-digit month (01-12)
/// - %d: 2-digit day (01-31)
/// - %H: 2-digit hour 24h (00-23)
/// - %I: 2-digit hour 12h (01-12)
/// - %M: 2-digit minute (00-59)
/// - %S: 2-digit second (00-59)
/// - %f: 6-digit microseconds (000000-999999)
/// - %p: AM/PM
/// - %z: Timezone offset (+0000)
/// - %Z: Timezone name (UTC)
/// - %%: Literal percent
pub const TimeFormat = struct {
    pattern: []const u8,

    pub const rfc3339 = TimeFormat{ .pattern = "%Y-%m-%dT%H:%M:%SZ" };
    pub const rfc3339_ms = TimeFormat{ .pattern = "%Y-%m-%dT%H:%M:%S.%fZ" };
    pub const iso8601_date = TimeFormat{ .pattern = "%Y-%m-%d" };
    pub const iso8601_time = TimeFormat{ .pattern = "%H:%M:%S" };
    pub const us_date = TimeFormat{ .pattern = "%m/%d/%Y" };
    pub const eu_date = TimeFormat{ .pattern = "%d/%m/%Y" };
    pub const us_datetime = TimeFormat{ .pattern = "%m/%d/%Y %I:%M:%S %p" };
    pub const sql_datetime = TimeFormat{ .pattern = "%Y-%m-%d %H:%M:%S" };
};

/// Custom formatted timestamp
/// Wraps a Timestamp with a custom format pattern for JSON serialization
pub fn FormattedTimestamp(comptime fmt: TimeFormat) type {
    return struct {
        const Self = @This();

        /// The underlying timestamp
        timestamp: Timestamp,

        /// Create from a Timestamp
        pub fn fromTimestamp(ts: Timestamp) Self {
            return .{ .timestamp = ts };
        }

        /// Create from Unix seconds
        pub fn fromUnix(seconds: i64) Self {
            return .{ .timestamp = Timestamp.fromUnix(seconds) };
        }

        /// Create from Unix milliseconds
        pub fn fromUnixMs(ms: i64) Self {
            return .{ .timestamp = Timestamp.fromUnixMs(ms) };
        }

        /// Get Unix seconds
        pub fn toUnix(self: Self) i64 {
            return self.timestamp.toUnix();
        }

        /// Get Unix milliseconds
        pub fn toUnixMs(self: Self) i64 {
            return self.timestamp.toUnixMs();
        }

        /// Format to string using the pattern
        pub fn format(self: Self, allocator: std.mem.Allocator) ![]u8 {
            return formatTimestamp(self.timestamp, fmt.pattern, allocator);
        }

        /// Parse from string using the pattern
        pub fn parse(s: []const u8) !Self {
            const ts = try parseTimestamp(s, fmt.pattern);
            return .{ .timestamp = ts };
        }

        /// Custom JSON marshaler
        pub fn jsonMarshal(self: Self, allocator: std.mem.Allocator) !Value {
            const s = try self.format(allocator);
            return .{ .str = s };
        }

        /// Custom JSON unmarshaler
        pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !Self {
            _ = allocator;
            if (value != .str) return error.TypeMismatch;
            return Self.parse(value.str);
        }
    };
}

/// Format a timestamp using a format pattern
/// Fails with `TimestampOutOfRange` outside the years 0000 to 9999.
pub fn formatTimestamp(ts: Timestamp, pattern: []const u8, allocator: std.mem.Allocator) ![]u8 {
    if (!ts.isExpressible()) return error.TimestampOutOfRange;
    const secs = ts.toUnix();
    const micros: u32 = @intCast(@mod(@divFloor(ts.nanos, std.time.ns_per_us), 1_000_000));

    // Convert to calendar date
    const days_since_epoch: i64 = @divFloor(secs, 86400);
    const secs_of_day: u32 = @intCast(@mod(secs, 86400));

    const date = daysToDate(days_since_epoch);
    const hour24 = secs_of_day / 3600;
    const minute = (secs_of_day % 3600) / 60;
    const second = secs_of_day % 60;
    const hour12 = if (hour24 == 0) 12 else if (hour24 > 12) hour24 - 12 else hour24;
    const am_pm: []const u8 = if (hour24 < 12) "AM" else "PM";

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    while (i < pattern.len) {
        if (pattern[i] == '%' and i + 1 < pattern.len) {
            const spec = pattern[i + 1];
            switch (spec) {
                'Y' => {
                    // 4-digit year
                    var buf: [5]u8 = undefined;
                    const year_u: u32 = @intCast(date.year);
                    const s = std.fmt.bufPrint(&buf, "{d:0>4}", .{year_u}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'y' => {
                    // 2-digit year
                    var buf: [3]u8 = undefined;
                    const year_u: u32 = @intCast(@mod(date.year, 100));
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{year_u}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'm' => {
                    // 2-digit month
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{date.month}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'd' => {
                    // 2-digit day
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{date.day}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'H' => {
                    // 2-digit hour 24h
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{hour24}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'I' => {
                    // 2-digit hour 12h
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{hour12}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'M' => {
                    // 2-digit minute
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{minute}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'S' => {
                    // 2-digit second
                    var buf: [3]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>2}", .{second}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'f' => {
                    // 6-digit microseconds
                    var buf: [7]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d:0>6}", .{micros}) catch unreachable;
                    try result.appendSlice(allocator, s);
                },
                'p' => {
                    // AM/PM
                    try result.appendSlice(allocator, am_pm);
                },
                'z' => {
                    // Timezone offset (always UTC)
                    try result.appendSlice(allocator, "+0000");
                },
                'Z' => {
                    // Timezone name
                    try result.appendSlice(allocator, "UTC");
                },
                '%' => {
                    // Literal percent
                    try result.append(allocator, '%');
                },
                else => {
                    // Unknown specifier, output as-is
                    try result.append(allocator, '%');
                    try result.append(allocator, spec);
                },
            }
            i += 2;
        } else {
            try result.append(allocator, pattern[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// Parse a timestamp from a string using a format pattern.
/// The pattern must cover the whole string, and the string the whole pattern.
pub fn parseTimestamp(s: []const u8, pattern: []const u8) !Timestamp {
    var year: u32 = 1970;
    var month: u32 = 1;
    var day: u32 = 1;
    var hour: u32 = 0;
    var minute: u32 = 0;
    var second: u32 = 0;
    var micros: u32 = 0;
    var is_pm = false;
    var is_12h = false;
    var tz_offset_secs: i64 = 0;

    var si: usize = 0; // string index
    var pi: usize = 0; // pattern index

    while (pi < pattern.len and si < s.len) {
        if (pattern[pi] == '%' and pi + 1 < pattern.len) {
            const spec = pattern[pi + 1];
            switch (spec) {
                'Y' => {
                    // 4-digit year
                    if (si + 4 > s.len) return error.InvalidFormat;
                    year = try parseDigits(s[si .. si + 4]);
                    si += 4;
                },
                'y' => {
                    // 2-digit year (assume 2000s)
                    if (si + 2 > s.len) return error.InvalidFormat;
                    const y2 = try parseDigits(s[si .. si + 2]);
                    year = if (y2 >= 70) 1900 + y2 else 2000 + y2;
                    si += 2;
                },
                'm' => {
                    // 2-digit month
                    if (si + 2 > s.len) return error.InvalidFormat;
                    month = try parseDigits(s[si .. si + 2]);
                    if (month < 1 or month > 12) return error.InvalidFormat;
                    si += 2;
                },
                'd' => {
                    // 2-digit day
                    if (si + 2 > s.len) return error.InvalidFormat;
                    day = try parseDigits(s[si .. si + 2]);
                    if (day < 1 or day > 31) return error.InvalidFormat;
                    si += 2;
                },
                'H' => {
                    // 2-digit hour 24h
                    if (si + 2 > s.len) return error.InvalidFormat;
                    hour = try parseDigits(s[si .. si + 2]);
                    if (hour > 23) return error.InvalidFormat;
                    si += 2;
                },
                'I' => {
                    // 2-digit hour 12h
                    if (si + 2 > s.len) return error.InvalidFormat;
                    hour = try parseDigits(s[si .. si + 2]);
                    if (hour < 1 or hour > 12) return error.InvalidFormat;
                    is_12h = true;
                    si += 2;
                },
                'M' => {
                    // 2-digit minute
                    if (si + 2 > s.len) return error.InvalidFormat;
                    minute = try parseDigits(s[si .. si + 2]);
                    if (minute > 59) return error.InvalidFormat;
                    si += 2;
                },
                'S' => {
                    // 2-digit second
                    if (si + 2 > s.len) return error.InvalidFormat;
                    second = try parseDigits(s[si .. si + 2]);
                    if (second > 60) return error.InvalidFormat; // Allow leap second
                    si += 2;
                },
                'f' => {
                    // 6-digit microseconds
                    if (si + 6 > s.len) return error.InvalidFormat;
                    micros = try parseDigits(s[si .. si + 6]);
                    si += 6;
                },
                'p' => {
                    // AM/PM
                    if (si + 2 > s.len) return error.InvalidFormat;
                    const ap = s[si .. si + 2];
                    if (std.mem.eql(u8, ap, "PM") or std.mem.eql(u8, ap, "pm")) {
                        is_pm = true;
                    } else if (std.mem.eql(u8, ap, "AM") or std.mem.eql(u8, ap, "am")) {
                        is_pm = false;
                    } else {
                        return error.InvalidFormat;
                    }
                    si += 2;
                },
                'z' => {
                    // Timezone offset (+0000 or +00:00)
                    if (si >= s.len) return error.InvalidFormat;
                    if (s[si] == 'Z' or s[si] == 'z') {
                        si += 1;
                    } else if (s[si] == '+' or s[si] == '-') {
                        const sign: i64 = if (s[si] == '-') -1 else 1;
                        si += 1;
                        if (si + 2 > s.len) return error.InvalidFormat;
                        const tz_hour = try parseDigits(s[si .. si + 2]);
                        if (tz_hour > 23) return error.InvalidFormat;
                        si += 2;
                        // Skip optional colon
                        if (si < s.len and s[si] == ':') si += 1;
                        if (si + 2 > s.len) return error.InvalidFormat;
                        const tz_min = try parseDigits(s[si .. si + 2]);
                        if (tz_min > 59) return error.InvalidFormat;
                        si += 2;
                        tz_offset_secs = sign * (@as(i64, tz_hour) * 3600 + @as(i64, tz_min) * 60);
                    } else return error.InvalidFormat;
                },
                'Z' => {
                    // Timezone name
                    if (!std.mem.startsWith(u8, s[si..], "UTC")) return error.InvalidFormat;
                    si += 3;
                },
                '%' => {
                    // Literal percent
                    if (s[si] != '%') return error.InvalidFormat;
                    si += 1;
                },
                else => {
                    // Unknown specifier, skip 2 chars in pattern
                },
            }
            pi += 2;
        } else {
            // Literal character must match
            if (s[si] != pattern[pi]) return error.InvalidFormat;
            si += 1;
            pi += 1;
        }
    }

    if (pi < pattern.len or si < s.len) return error.InvalidFormat;

    // Convert 12h to 24h if needed
    if (is_12h) {
        if (is_pm and hour < 12) {
            hour += 12;
        } else if (!is_pm and hour == 12) {
            hour = 0;
        }
    }

    try checkDate(year, month, day);
    const total_secs = secondsOf(year, month, day, hour, minute, second) - tz_offset_secs;
    const ts: Timestamp = .{ .nanos = total_secs * std.time.ns_per_s + micros * std.time.ns_per_us };
    return if (ts.isExpressible()) ts else error.InvalidFormat;
}

// ============================================================================
// FormattedTimestamp Tests
// ============================================================================

test "formatTimestamp basic" {
    const allocator = std.testing.allocator;
    const ts = Timestamp.fromUnix(1705314600); // 2024-01-15T10:30:00Z

    const s1 = try formatTimestamp(ts, "%Y-%m-%d", allocator);
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("2024-01-15", s1);

    const s2 = try formatTimestamp(ts, "%H:%M:%S", allocator);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("10:30:00", s2);

    const s3 = try formatTimestamp(ts, "%Y/%m/%d %H:%M", allocator);
    defer allocator.free(s3);
    try std.testing.expectEqualStrings("2024/01/15 10:30", s3);
}

test "formatTimestamp 12h clock" {
    const allocator = std.testing.allocator;
    const ts = Timestamp.fromUnix(1705314600); // 2024-01-15T10:30:00Z (10 AM)

    const s = try formatTimestamp(ts, "%I:%M %p", allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("10:30 AM", s);

    const ts_pm = Timestamp.fromUnix(1705314600 + 12 * 3600); // 10 PM
    const s_pm = try formatTimestamp(ts_pm, "%I:%M %p", allocator);
    defer allocator.free(s_pm);
    try std.testing.expectEqualStrings("10:30 PM", s_pm);
}

test "formatTimestamp microseconds" {
    const allocator = std.testing.allocator;
    const ts = Timestamp.fromUnixMs(1705314600123); // with .123 seconds

    const s = try formatTimestamp(ts, "%Y-%m-%d %H:%M:%S.%f", allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00.123000", s);
}

test "parseTimestamp basic" {
    const ts1 = try parseTimestamp("2024-01-15", "%Y-%m-%d");
    try std.testing.expectEqual(@as(i64, 1705276800), ts1.toUnix()); // Midnight 2024-01-15

    const ts2 = try parseTimestamp("2024-01-15 10:30:00", "%Y-%m-%d %H:%M:%S");
    try std.testing.expectEqual(@as(i64, 1705314600), ts2.toUnix());
}

test "parseTimestamp 12h clock" {
    const ts1 = try parseTimestamp("01/15/2024 10:30:00 AM", "%m/%d/%Y %I:%M:%S %p");
    try std.testing.expectEqual(@as(i64, 1705314600), ts1.toUnix());

    const ts2 = try parseTimestamp("01/15/2024 10:30:00 PM", "%m/%d/%Y %I:%M:%S %p");
    try std.testing.expectEqual(@as(i64, 1705314600 + 12 * 3600), ts2.toUnix());
}

test "parseTimestamp with timezone" {
    const ts1 = try parseTimestamp("2024-01-15T10:30:00Z", "%Y-%m-%dT%H:%M:%S%z");
    try std.testing.expectEqual(@as(i64, 1705314600), ts1.toUnix());

    const ts2 = try parseTimestamp("2024-01-15T11:30:00+01:00", "%Y-%m-%dT%H:%M:%S%z");
    try std.testing.expectEqual(@as(i64, 1705314600), ts2.toUnix()); // Same UTC time
}

test "FormattedTimestamp type" {
    const allocator = std.testing.allocator;
    const SqlTimestamp = FormattedTimestamp(TimeFormat.sql_datetime);

    const ts = SqlTimestamp.fromUnix(1705314600);
    const s = try ts.format(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", s);

    const parsed = try SqlTimestamp.parse("2024-01-15 10:30:00");
    try std.testing.expectEqual(@as(i64, 1705314600), parsed.toUnix());
}

test "FormattedTimestamp US date" {
    const allocator = std.testing.allocator;
    const UsDate = FormattedTimestamp(TimeFormat.us_date);

    const ts = UsDate.fromUnix(1705276800); // 2024-01-15 midnight
    const s = try ts.format(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("01/15/2024", s);

    const parsed = try UsDate.parse("01/15/2024");
    try std.testing.expectEqual(@as(i64, 1705276800), parsed.toUnix());
}

test "FormattedTimestamp EU date" {
    const allocator = std.testing.allocator;
    const EuDate = FormattedTimestamp(TimeFormat.eu_date);

    const ts = EuDate.fromUnix(1705276800); // 2024-01-15 midnight
    const s = try ts.format(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("15/01/2024", s);

    const parsed = try EuDate.parse("15/01/2024");
    try std.testing.expectEqual(@as(i64, 1705276800), parsed.toUnix());
}

test "FormattedTimestamp JSON marshal/unmarshal" {
    const allocator = std.testing.allocator;
    const SqlTimestamp = FormattedTimestamp(TimeFormat.sql_datetime);

    const ts = SqlTimestamp.fromUnix(1705314600);
    const v = try ts.jsonMarshal(allocator);
    defer allocator.free(v.str);
    try std.testing.expectEqualStrings("2024-01-15 10:30:00", v.str);

    const parsed = try SqlTimestamp.jsonUnmarshal(allocator, v);
    try std.testing.expectEqual(@as(i64, 1705314600), parsed.toUnix());
}

test "Timestamp refuses what RFC 3339 cannot express" {
    const allocator = std.testing.allocator;
    const invalid = [_][]const u8{
        "-009-01-01T00:00:00Z",
        "+009-01-01T00:00:00Z",
        "2024-+1-01T00:00:00Z",
        "0000-01-01T00:00:00+00:01",
        "9999-12-31T23:59:59-00:01",
        "2024-02-30T00:00:00Z",
        "2023-02-29T00:00:00Z",
        "2024-01-01T00:00:00Zx",
        "2024-01-01T00:00:00 ",
        "2024-01-01T00:00:00.",
        "2024-01-01T00:00:00.Z",
        "2024-01-01T00:00:00.5",
        "2024-01-01T00:00:00+99:99",
        "2024-01-01T00:00:00+24:00",
        "2024-01-01T00:00:00+1:000",
        "2024-01-01T00:00:00+01:00Z",
    };
    for (invalid) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectError(error.InvalidFormat, Timestamp.fromRfc3339(text));
    }
    for ([_][]const u8{ "9223372036854775807", "-9223372036854775808", "-99999999999", "253402300800", "-62167219201" }) |lexeme| {
        const number: Value = .{ .num = .{ .lexeme = lexeme, .sign = 1, .digits = "1", .exp10 = 0 } };
        try std.testing.expectError(error.InvalidFormat, Timestamp.jsonUnmarshal(allocator, number));
    }
    for ([_][]const u8{ "0000-01-01T00:00:00Z", "0000-02-29T12:00:00Z", "0000-03-01T00:00:00Z", "9999-12-31T23:59:59Z" }) |text| {
        const written = try (try Timestamp.fromRfc3339(text)).toRfc3339(allocator);
        defer allocator.free(written);
        try std.testing.expectEqualStrings(text, written);
    }
}

test "writing a timestamp out of range is an error" {
    const allocator = std.testing.allocator;
    for ([_]i128{ -62167219201, 253402300800, std.math.maxInt(i64), std.math.minInt(i64), std.math.maxInt(i96) }) |seconds| {
        const ts = Timestamp.fromUnixNs(seconds * std.time.ns_per_s);
        try std.testing.expectError(error.TimestampOutOfRange, ts.toRfc3339(allocator));
        try std.testing.expectError(error.TimestampOutOfRange, formatTimestamp(ts, "%Y", allocator));
    }
}

test "parseTimestamp reads the whole text" {
    const pattern = "%Y-%m-%dT%H:%M:%S%z";
    try std.testing.expectEqual(@as(i64, 1705311000), (try parseTimestamp("2024-01-15T10:30:00+0100", pattern)).toUnix());
    try std.testing.expectEqual(@as(i64, 1705311000), (try parseTimestamp("2024-01-15T10:30:00+01:00", pattern)).toUnix());
    for ([_][]const u8{
        "2024-01-15",
        "2024-01-15T10:30:00",
        "2024-01-15T10:30:00Zx",
        "2024-01-15T10:30:00x",
        "2024-02-30T10:30:00Z",
        "-024-01-15T10:30:00Z",
        "0000-01-01T00:00:00+0100",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectError(error.InvalidFormat, parseTimestamp(text, pattern));
    }
}

test "fractions of a second keep their place" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { i128, []const u8 }{
        .{ 250_000_000, "1970-01-01T00:00:00.25Z" },
        .{ 500_000_000, "1970-01-01T00:00:00.5Z" },
        .{ 50_000_000, "1970-01-01T00:00:00.05Z" },
        .{ 1, "1970-01-01T00:00:00.000000001Z" },
        .{ 100, "1970-01-01T00:00:00.0000001Z" },
        .{ 999_999_999, "1970-01-01T00:00:00.999999999Z" },
        .{ -250_000_000, "1969-12-31T23:59:59.75Z" },
        .{ -1, "1969-12-31T23:59:59.999999999Z" },
        .{ -std.time.ns_per_s, "1969-12-31T23:59:59Z" },
    };
    for (cases) |case| {
        const text = try Timestamp.fromUnixNs(case[0]).toRfc3339(allocator);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(case[1], text);
        try std.testing.expectEqual(case[0], (try Timestamp.fromRfc3339(text)).nanos);
    }
    const micros = try formatTimestamp(Timestamp.fromUnixNs(-250_000_000), "%S.%f", allocator);
    defer allocator.free(micros);
    try std.testing.expectEqualStrings("59.750000", micros);
}

test "seconds and milliseconds saturate" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const long = try Duration.fromIso8601("P999999999999Y");
    try std.testing.expectEqual(max, long.toSeconds());
    try std.testing.expectEqual(max, long.toMs());
    for ([_]i128{ std.math.minInt(i128), std.math.maxInt(i128) }, [_]i64{ min, max }) |nanos, limit| {
        try std.testing.expectEqual(limit, Timestamp.fromUnixNs(nanos).toUnix());
        try std.testing.expectEqual(limit, Timestamp.fromUnixNs(nanos).toUnixMs());
        try std.testing.expectEqual(limit, Duration.fromNanos(nanos).toSeconds());
        try std.testing.expectEqual(limit, Duration.fromNanos(nanos).toMs());
    }
    try std.testing.expectEqual(@as(i64, -1), Duration.fromNanos(-1).toSeconds());
}

test "durations of any size can be written and read" {
    const allocator = std.testing.allocator;
    for ([_]i128{ std.math.minInt(i128), std.math.minInt(i128) + 1, -1_500_000_000, 0, 90_000_000_000 }) |nanos| {
        const text = try Duration.fromNanos(nanos).toIso8601(allocator);
        defer allocator.free(text);
        try std.testing.expectEqual(nanos < 0, text[0] == '-');
        if (nanos < -1_000_000_000_000) continue;
        try std.testing.expectEqual(nanos, (try Duration.fromIso8601(text)).nanos);
    }
}

test "timestamps as numbers are normalized" {
    const allocator = std.testing.allocator;
    inline for (.{ UnixTimestamp{ .seconds = -1_700_000_000 }, UnixTimestampMs{ .milliseconds = -1_700_000_000 } }) |ts| {
        const value = try ts.jsonMarshal(allocator);
        defer value_mod.free(allocator, value);
        try std.testing.expectEqualStrings("-1700000000", value.num.lexeme);
        try std.testing.expectEqualStrings("17", value.num.digits);
        try std.testing.expectEqual(@as(i32, 8), value.num.exp10);
        try std.testing.expectEqual(@as(i8, -1), value.num.sign);
    }
}
