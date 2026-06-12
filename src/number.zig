// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Normalized Base-10 Decimal Number Representation
//!
//! Provides exact decimal arithmetic without IEEE floating point rounding.
//! Numbers are stored as: sign * digits * 10^exp10

const std = @import("std");
const json = @import("json.zig");

const Number = json.Number;

/// Parse a number lexeme into normalized form
pub fn parseNumber(lexeme: []const u8, a: std.mem.Allocator) !Number {
    var sign: i8 = 1;
    var pos: usize = 0;

    // Handle sign
    if (lexeme.len > 0 and lexeme[0] == '-') {
        sign = -1;
        pos = 1;
    }

    // Parse integer part
    const int_start = pos;
    var int_end = pos;
    while (int_end < lexeme.len and lexeme[int_end] >= '0' and lexeme[int_end] <= '9') {
        int_end += 1;
    }

    // Parse fractional part
    var frac_digits: usize = 0;
    if (int_end < lexeme.len and lexeme[int_end] == '.') {
        pos = int_end + 1;
        while (pos < lexeme.len and lexeme[pos] >= '0' and lexeme[pos] <= '9') {
            pos += 1;
            frac_digits += 1;
        }
    } else {
        pos = int_end;
    }

    // Parse exponent
    var exp10: i32 = 0;
    if (pos < lexeme.len and (lexeme[pos] == 'e' or lexeme[pos] == 'E')) {
        pos += 1;
        var exp_sign: i32 = 1;
        if (pos < lexeme.len and lexeme[pos] == '+') {
            pos += 1;
        } else if (pos < lexeme.len and lexeme[pos] == '-') {
            exp_sign = -1;
            pos += 1;
        }

        // SEC-0004 / QUAL-0012: accumulate with saturating arithmetic so an
        // absurdly long exponent run (e.g. "1e9999999999") clamps to the i32
        // limit instead of overflowing and panicking. A saturated magnitude is
        // already handled correctly downstream (the value is effectively
        // +/-inf or 0 for float conversion).
        var exp_val: i32 = 0;
        while (pos < lexeme.len and lexeme[pos] >= '0' and lexeme[pos] <= '9') {
            const digit: i32 = @intCast(lexeme[pos] - '0');
            exp_val = exp_val *| 10 +| digit;
            pos += 1;
        }
        // Saturating negation: 0 -| exp_val keeps the magnitude in i32 range.
        exp10 = if (exp_sign < 0) 0 -| exp_val else exp_val;
    }

    // Adjust exponent for fractional digits (saturating: a multi-GB fractional
    // part must not overflow the i32 exponent).
    const frac_i32: i32 = std.math.cast(i32, frac_digits) orelse std.math.maxInt(i32);
    exp10 -|= frac_i32;

    // Build digit string (integer + fractional parts)
    var digits_buf: std.ArrayList(u8) = .empty;
    errdefer digits_buf.deinit(a);

    for (lexeme[int_start..int_end]) |c| {
        try digits_buf.append(a, c);
    }

    if (int_end < lexeme.len and lexeme[int_end] == '.') {
        for (lexeme[int_end + 1 ..][0..frac_digits]) |c| {
            try digits_buf.append(a, c);
        }
    }

    // Normalize: strip leading zeros (keep at least one digit) by advancing a
    // start index instead of shifting the buffer on each zero.
    // SEC-0012 / PERF-0004: front-removal in a loop is O(n^2); slicing is O(n).
    // Note: leading zeros don't affect the exponent.
    var start: usize = 0;
    while (start + 1 < digits_buf.items.len and digits_buf.items[start] == '0') {
        start += 1;
    }

    // Compute the trailing-zero strip over the post-leading-zero slice, keeping
    // at least one digit. Each stripped trailing zero bumps the exponent.
    // (end > start + 1 also guards an empty buffer, where end == start == 0.)
    var end: usize = digits_buf.items.len;
    while (end > start + 1 and digits_buf.items[end - 1] == '0') {
        end -= 1;
        exp10 +|= 1;
    }

    const normalized = digits_buf.items[start..end];

    // Special case: zero
    if (normalized.len == 1 and normalized[0] == '0') {
        sign = 1;
        exp10 = 0;
    }

    const digits = try a.dupe(u8, normalized);
    digits_buf.deinit(a);

    return .{
        .lexeme = lexeme,
        .sign = sign,
        .digits = digits,
        .exp10 = exp10,
    };
}

/// Check if a number represents an integer (no fractional part)
pub fn isInteger(n: Number) bool {
    if (n.exp10 >= 0) return true;

    const neg_exp: usize = @intCast(-n.exp10);
    if (neg_exp > n.digits.len) return false;

    // Check that trailing digits (fractional part) are all zeros
    return allZeros(n.digits[n.digits.len - neg_exp ..]);
}

fn allZeros(s: []const u8) bool {
    for (s) |c| {
        if (c != '0') return false;
    }
    return true;
}

/// True iff every byte of `s` is an ASCII decimal digit '0'-'9'. Used by
/// isMultipleOf (SEC-0023) to reject non-normalized mantissas before the
/// `(c - '0')` modulus loops, which would otherwise underflow or compute a
/// bogus result on bytes like '.', 'e', 'N', 'I', or '-'.
fn isDecimalDigits(s: []const u8) bool {
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Compare two numbers: returns -1 if a < b, 0 if a == b, 1 if a > b
pub fn compare(a: Number, b: Number) i32 {
    // Handle zeros
    const a_zero = a.digits.len == 1 and a.digits[0] == '0';
    const b_zero = b.digits.len == 1 and b.digits[0] == '0';

    if (a_zero and b_zero) return 0;
    if (a_zero) return if (b.sign == -1) 1 else -1;
    if (b_zero) return if (a.sign == -1) -1 else 1;

    // Different signs
    if (a.sign != b.sign) {
        return if (a.sign > b.sign) 1 else -1;
    }

    const sign_mult: i32 = a.sign;

    // Compare magnitudes (number of digits before decimal point)
    const a_mag: i64 = @as(i64, @intCast(a.digits.len)) + a.exp10;
    const b_mag: i64 = @as(i64, @intCast(b.digits.len)) + b.exp10;

    if (a_mag != b_mag) {
        return if (a_mag > b_mag) sign_mult else -sign_mult;
    }

    // Compare digit by digit
    const min_len = @min(a.digits.len, b.digits.len);
    for (a.digits[0..min_len], b.digits[0..min_len]) |ad, bd| {
        if (ad != bd) {
            return if (ad > bd) sign_mult else -sign_mult;
        }
    }

    // Longer number wins
    if (a.digits.len != b.digits.len) {
        return if (a.digits.len > b.digits.len) sign_mult else -sign_mult;
    }

    return 0;
}

/// Check if n is a multiple of div (n mod div == 0).
///
/// n   = n.digits   * 10^n.exp10
/// div = div.digits * 10^div.exp10
///
/// n is a multiple of div iff (n.digits * 10^(n.exp10 - div.exp10)) mod
/// div.digits == 0 (when the exponent difference is non-negative).
///
/// SEC-0003: the exponent difference is attacker-controlled (up to ~4e9), so we
/// must never materialize a zero-padded digit string. Instead the 10^exp_diff
/// factor is folded in with modular exponentiation, which is O(log exp_diff).
/// SEC-0010: the divisor may exceed u64, so a big-integer fallback is used when
/// it does not fit; the u64 fast path uses u128 intermediates to avoid overflow.
pub fn isMultipleOf(n: Number, div: Number) bool {
    // SEC-0023: the digit-only fast/slow paths below do `(c - '0')`, which
    // underflows or yields a nonsense modulus if `digits` carries non-decimal
    // bytes. The canonical JSON parser guarantees decimal-only `digits`, but
    // other producers (notably CBOR float / NaN / Infinity decode) do not. A
    // non-decimal mantissa (NaN, Infinity, "3.14", "1.5e20", ...) is never an
    // exact integer multiple of anything, and a non-decimal divisor is not a
    // valid modulus base, so short-circuit to "not a multiple" rather than
    // panicking or computing a bogus result.
    if (!isDecimalDigits(n.digits) or !isDecimalDigits(div.digits)) return false;

    // Division by zero
    if (div.digits.len == 1 and div.digits[0] == '0') return false;

    // Zero is multiple of everything
    if (n.digits.len == 1 and n.digits[0] == '0') return true;

    // If n has fewer fractional digits than div, it can't be a multiple.
    // Compute the difference in i64 so i32 endpoints cannot overflow.
    const exp_diff: i64 = @as(i64, n.exp10) - @as(i64, div.exp10);
    if (exp_diff < 0) return false;

    // u64 fast path when the divisor fits; otherwise big-integer fallback.
    if (stringToU64Checked(div.digits)) |div_val| {
        if (div_val == 0) return false;
        // r = n.digits mod div_val
        var r: u64 = 0;
        for (n.digits) |c| {
            r = @intCast((@as(u128, r) * 10 + (c - '0')) % div_val);
        }
        // r = r * (10^exp_diff mod div_val) mod div_val
        const pow = powMod(10, @intCast(exp_diff), div_val);
        r = @intCast((@as(u128, r) * pow) % div_val);
        return r == 0;
    }

    return bigIntMultipleOf(n.digits, div.digits, @intCast(exp_diff));
}

/// Modular exponentiation: base^exp mod m. O(log exp), no overflow (u128 acc).
fn powMod(base: u64, exp: u64, m: u64) u64 {
    if (m == 1) return 0;
    var result: u64 = 1;
    var b: u64 = base % m;
    var e: u64 = exp;
    while (e > 0) {
        if (e & 1 == 1) {
            result = @intCast((@as(u128, result) * b) % m);
        }
        e >>= 1;
        b = @intCast((@as(u128, b) * b) % m);
    }
    return result;
}

/// Big-integer fallback for divisors that exceed u64. Computes
/// (dividend_digits * 10^exp_diff) mod divisor_digits == 0 without ever
/// materializing the zero padding: it reduces dividend_digits mod divisor,
/// then multiplies by 10^exp_diff via modular exponentiation in big-int space.
fn bigIntMultipleOf(dividend: []const u8, divisor: []const u8, exp_diff: u64) bool {
    const a = std.heap.page_allocator;
    const big = std.math.big.int;

    var d = big.Managed.init(a) catch return false; // divisor
    defer d.deinit();
    setFromDecimal(&d, divisor) catch return false;
    if (d.eqlZero()) return false;

    var r = big.Managed.init(a) catch return false; // running remainder
    defer r.deinit();
    setFromDecimal(&r, dividend) catch return false;

    var q = big.Managed.init(a) catch return false;
    defer q.deinit();

    // r = dividend mod d
    q.divFloor(&r, &r, &d) catch return false;

    // ten = 10 mod d
    var ten = big.Managed.initSet(a, @as(u64, 10)) catch return false;
    defer ten.deinit();
    {
        var tq = big.Managed.init(a) catch return false;
        defer tq.deinit();
        var tr = big.Managed.init(a) catch return false;
        defer tr.deinit();
        tq.divFloor(&tr, &ten, &d) catch return false;
        ten.swap(&tr);
    }

    // r = r * (10^exp_diff mod d) mod d, via square-and-multiply.
    var base = big.Managed.init(a) catch return false;
    defer base.deinit();
    base.copy(ten.toConst()) catch return false;

    var tmp = big.Managed.init(a) catch return false;
    defer tmp.deinit();
    var rem = big.Managed.init(a) catch return false;
    defer rem.deinit();

    var e: u64 = exp_diff;
    while (e > 0) {
        if (e & 1 == 1) {
            // r = (r * base) mod d
            tmp.mul(&r, &base) catch return false;
            q.divFloor(&rem, &tmp, &d) catch return false;
            r.swap(&rem);
        }
        e >>= 1;
        if (e == 0) break;
        // base = (base * base) mod d
        tmp.mul(&base, &base) catch return false;
        q.divFloor(&rem, &tmp, &d) catch return false;
        base.swap(&rem);
    }

    return r.eqlZero();
}

fn setFromDecimal(m: *std.math.big.int.Managed, digits: []const u8) !void {
    try m.set(0);
    var ten = try std.math.big.int.Managed.initSet(m.allocator, @as(u64, 10));
    defer ten.deinit();
    var tmp = try std.math.big.int.Managed.init(m.allocator);
    defer tmp.deinit();
    for (digits) |c| {
        try tmp.mul(m, &ten);
        try m.copy(tmp.toConst());
        try m.addScalar(m, @as(u64, c - '0'));
    }
}

/// Parse a decimal digit string into a u64, returning null if it overflows.
fn stringToU64Checked(s: []const u8) ?u64 {
    var result: u64 = 0;
    for (s) |c| {
        const m = std.math.mul(u64, result, 10) catch return null;
        result = std.math.add(u64, m, @as(u64, c - '0')) catch return null;
    }
    return result;
}

test "parse number - integer" {
    const n = try parseNumber("123", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqual(@as(i8, 1), n.sign);
    try std.testing.expectEqualStrings("123", n.digits);
    try std.testing.expectEqual(@as(i32, 0), n.exp10);
}

test "parse number - negative" {
    const n = try parseNumber("-42", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqual(@as(i8, -1), n.sign);
    try std.testing.expectEqualStrings("42", n.digits);
}

test "parse number - decimal" {
    const n = try parseNumber("3.14", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("314", n.digits);
    try std.testing.expectEqual(@as(i32, -2), n.exp10);
}

test "parse number - exponent" {
    const n = try parseNumber("1e10", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("1", n.digits);
    try std.testing.expectEqual(@as(i32, 10), n.exp10);
}

test "parse number - zero" {
    const n = try parseNumber("0", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqual(@as(i8, 1), n.sign); // Normalized to positive
    try std.testing.expectEqualStrings("0", n.digits);
    try std.testing.expectEqual(@as(i32, 0), n.exp10);
}

test "isInteger" {
    const int_num = try parseNumber("42", std.testing.allocator);
    defer std.testing.allocator.free(int_num.digits);
    try std.testing.expect(isInteger(int_num));

    const float_num = try parseNumber("3.14", std.testing.allocator);
    defer std.testing.allocator.free(float_num.digits);
    try std.testing.expect(!isInteger(float_num));

    const whole_float = try parseNumber("3.0", std.testing.allocator);
    defer std.testing.allocator.free(whole_float.digits);
    try std.testing.expect(isInteger(whole_float));
}

test "compare numbers" {
    const a = try parseNumber("100", std.testing.allocator);
    defer std.testing.allocator.free(a.digits);
    const b = try parseNumber("99", std.testing.allocator);
    defer std.testing.allocator.free(b.digits);
    try std.testing.expect(compare(a, b) > 0);

    const c = try parseNumber("-5", std.testing.allocator);
    defer std.testing.allocator.free(c.digits);
    const d = try parseNumber("5", std.testing.allocator);
    defer std.testing.allocator.free(d.digits);
    try std.testing.expect(compare(c, d) < 0);
}

test "isMultipleOf" {
    const n = try parseNumber("10", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    const div = try parseNumber("5", std.testing.allocator);
    defer std.testing.allocator.free(div.digits);
    try std.testing.expect(isMultipleOf(n, div));

    const n2 = try parseNumber("10", std.testing.allocator);
    defer std.testing.allocator.free(n2.digits);
    const div2 = try parseNumber("3", std.testing.allocator);
    defer std.testing.allocator.free(div2.digits);
    try std.testing.expect(!isMultipleOf(n2, div2));
}

// SEC-0004 / QUAL-0012: exponent accumulation must not overflow / panic.
test "parse number - absurdly large exponent does not panic" {
    // Huge positive exponent: must return a defined result (clamped), not panic.
    const n = try parseNumber("1e9999999999", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("1", n.digits);
    // Exponent is saturated to the i32 ceiling rather than overflowing.
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), n.exp10);
    try std.testing.expectEqual(@as(i8, 1), n.sign);
}

test "parse number - absurdly large negative exponent does not panic" {
    const n = try parseNumber("1e-9999999999", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("1", n.digits);
    // Saturating negation clamps to -maxInt(i32), a defined finite sentinel.
    try std.testing.expectEqual(@as(i32, -std.math.maxInt(i32)), n.exp10);
    try std.testing.expectEqual(@as(i8, 1), n.sign);
}

test "parse number - many exponent digits with leading zeros do not panic" {
    // Exponent value itself is small (3) but spelled with a huge digit run.
    const n = try parseNumber("1e00000000000000000003", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("1", n.digits);
    try std.testing.expectEqual(@as(i32, 3), n.exp10);
}

// SEC-0003: isMultipleOf must not materialize an attacker-sized zero string.
test "isMultipleOf - huge exponent difference is bounded" {
    // Instance 1e2000000000 vs small divisor: must return without OOM.
    const n = try parseNumber("1e2000000000", std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    const div = try parseNumber("5", std.testing.allocator);
    defer std.testing.allocator.free(div.digits);
    // 1e2000000000 == 1 followed by 2e9 zeros; divisible by 5.
    try std.testing.expect(isMultipleOf(n, div));

    const div3 = try parseNumber("3", std.testing.allocator);
    defer std.testing.allocator.free(div3.digits);
    // 10^2000000000 mod 3 == 1, so not a multiple of 3.
    try std.testing.expect(!isMultipleOf(n, div3));

    const div7 = try parseNumber("7", std.testing.allocator);
    defer std.testing.allocator.free(div7.digits);
    // 10^2000000000 mod 7: 10^k mod 7 cycles with period 6; 2000000000 mod 6 == 2,
    // 10^2 mod 7 == 2, so not a multiple of 7.
    try std.testing.expect(!isMultipleOf(n, div7));
}

// SEC-0010: divisor exceeding u64 must not overflow/panic.
test "isMultipleOf - divisor larger than u64 does not panic" {
    // 25-digit divisor exceeds u64 (~1.8e19).
    const div = try parseNumber("9999999999999999999999999", std.testing.allocator);
    defer std.testing.allocator.free(div.digits);

    // A clean multiple of that divisor.
    const n_multiple = try parseNumber("19999999999999999999999998", std.testing.allocator);
    defer std.testing.allocator.free(n_multiple.digits);
    try std.testing.expect(isMultipleOf(n_multiple, div));

    // Not a multiple.
    const n_not = try parseNumber("19999999999999999999999999", std.testing.allocator);
    defer std.testing.allocator.free(n_not.digits);
    try std.testing.expect(!isMultipleOf(n_not, div));
}

// SEC-0012 / PERF-0004: leading-zero normalization is correct (and O(n)).
test "parse number - thousands of leading zeros normalize correctly" {
    var buf: [5005]u8 = undefined;
    @memset(buf[0..5000], '0');
    buf[5000] = '1';
    buf[5001] = '2';
    buf[5002] = '3';
    const lexeme = buf[0..5003];
    const n = try parseNumber(lexeme, std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("123", n.digits);
    try std.testing.expectEqual(@as(i32, 0), n.exp10);
    try std.testing.expectEqual(@as(i8, 1), n.sign);
}

test "parse number - all zeros normalizes to zero" {
    var buf: [1000]u8 = undefined;
    @memset(&buf, '0');
    const n = try parseNumber(&buf, std.testing.allocator);
    defer std.testing.allocator.free(n.digits);
    try std.testing.expectEqualStrings("0", n.digits);
    try std.testing.expectEqual(@as(i32, 0), n.exp10);
    try std.testing.expectEqual(@as(i8, 1), n.sign);
}

// SEC-0023: isMultipleOf must never underflow `(c - '0')` or panic when a
// Number carries a non-digit-only `.digits` slice (as produced by CBOR float /
// NaN / Infinity decode paths, which do not go through parseNumber). A
// non-decimal-digit mantissa is never an integer multiple of anything, so the
// defined result is `false`.
test "isMultipleOf - non-digit mantissa does not panic (SEC-0023)" {
    const div = Number{ .lexeme = "2", .sign = 1, .digits = "2", .exp10 = 0 };

    // Fractional mantissa with a '.' (e.g. "3.14"): '.' - '0' would underflow u8.
    const dotty = Number{ .lexeme = "3.14", .sign = 1, .digits = "3.14", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(dotty, div));

    // Scientific mantissa with an 'e' (e.g. "1.5e20").
    const exp_str = Number{ .lexeme = "1.5e20", .sign = 1, .digits = "1.5e20", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(exp_str, div));

    // NaN sentinel mantissa.
    const nan = Number{ .lexeme = "NaN", .sign = 1, .digits = "NaN", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(nan, div));

    // Infinity sentinel mantissa.
    const inf = Number{ .lexeme = "Infinity", .sign = 1, .digits = "Infinity", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(inf, div));

    // Non-digit divisor must also be rejected (never a valid modulus base).
    const bad_div = Number{ .lexeme = "Infinity", .sign = 1, .digits = "Infinity", .exp10 = 0 };
    const ten = Number{ .lexeme = "10", .sign = 1, .digits = "10", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(ten, bad_div));

    // Big-int fallback path (divisor exceeds u64) with a non-digit dividend must
    // also stay panic-safe.
    const big_div = Number{ .lexeme = "99999999999999999999", .sign = 1, .digits = "99999999999999999999", .exp10 = 0 };
    try std.testing.expect(!isMultipleOf(dotty, big_div));
}
