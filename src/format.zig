// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! The formats of JSON Schema strings that `validate` checks itself.

const std = @import("std");

pub const Format = enum {
    /// RFC 3339
    @"date-time",
    date,
    time,
    /// A mailbox of RFC 5321, without comments
    email,
    /// RFC 1123. The Unicode form of a label with `xn--` is not checked.
    hostname,
    /// Four decimal numbers without leading zeros
    ipv4,
    /// RFC 4291, without a zone
    ipv6,
    /// RFC 3986, with a scheme
    uri,
    /// RFC 3986, with or without a scheme
    @"uri-reference",
    /// RFC 4122, of any version
    uuid,
    /// A pattern that the `pattern` keyword can have. `matches` does not check it.
    regex,
};

/// Whether `text` has the format `format`, in time linear in its length. Always
/// true for `.regex`.
pub fn matches(format: Format, text: []const u8) bool {
    return switch (format) {
        .@"date-time" => text.len > 11 and std.ascii.toUpper(text[10]) == 'T' and isDate(text[0..10]) and isTime(text[11..]),
        .date => isDate(text),
        .time => isTime(text),
        .email => isEmail(text),
        .hostname => isHostname(text),
        .ipv4 => isIpv4(text),
        .ipv6 => isIpv6(text),
        .uri => isUriReference(text, true),
        .@"uri-reference" => isUriReference(text, false),
        .uuid => isUuid(text),
        .regex => true,
    };
}

/// The value of a number that consists of `len` digits
fn number(text: []const u8, len: usize) ?u16 {
    if (text.len != len) return null;
    var value: u16 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// YYYY-MM-DD
fn isDate(text: []const u8) bool {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return false;
    const year = number(text[0..4], 4) orelse return false;
    const month = number(text[5..7], 2) orelse return false;
    const day = number(text[8..10], 2) orelse return false;
    if (month < 1 or month > 12 or day < 1) return false;
    return day <= std.time.epoch.getDaysInMonth(year, @enumFromInt(month));
}

/// HH:MM:SS, with or without a fraction, and then Z, +HH:MM or -HH:MM
fn isTime(text: []const u8) bool {
    if (text.len < 9 or text[2] != ':' or text[5] != ':') return false;
    const hour = number(text[0..2], 2) orelse return false;
    const minute = number(text[3..5], 2) orelse return false;
    const second = number(text[6..8], 2) orelse return false;
    if (hour > 23 or minute > 59 or second > 60) return false;

    var zone = text[8..];
    if (zone[0] == '.') {
        const end = std.mem.indexOfNonePos(u8, zone, 1, "0123456789") orelse return false;
        if (end == 1) return false;
        zone = zone[end..];
    }
    var offset: i32 = 0;
    if (!std.mem.eql(u8, zone, "Z") and !std.mem.eql(u8, zone, "z")) {
        if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return false;
        const hours = number(zone[1..3], 2) orelse return false;
        const minutes = number(zone[4..6], 2) orelse return false;
        if (hours > 23 or minutes > 59) return false;
        offset = @as(i32, hours) * 60 + minutes;
        if (zone[0] == '-') offset = -offset;
    }
    // Leap seconds are added at the end of a day in UTC.
    return second < 60 or @mod(@as(i32, hour) * 60 + minute - offset, 24 * 60) == 24 * 60 - 1;
}

fn isEmail(text: []const u8) bool {
    if (text.len > 254) return false;
    const at = if (text.len > 0 and text[0] == '"')
        quotedLen(text) orelse return false
    else
        std.mem.indexOfScalar(u8, text, '@') orelse return false;
    if (at > 64 or at >= text.len or text[at] != '@') return false;
    if (text[0] != '"') {
        var atoms = std.mem.splitScalar(u8, text[0..at], '.');
        while (atoms.next()) |atom| {
            if (atom.len == 0) return false;
            for (atom) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-/=?^_`{|}~", c) == null) return false;
        }
    }

    const domain = text[at + 1 ..];
    if (domain.len < 2 or domain[0] != '[') return isHostname(domain);
    if (domain[domain.len - 1] != ']') return false;
    const address = domain[1 .. domain.len - 1];
    if (std.ascii.startsWithIgnoreCase(address, "IPv6:")) return isIpv6(address["IPv6:".len..]);
    return isIpv4(address);
}

/// The length of the quoted string at the start of `text`
fn quotedLen(text: []const u8) ?usize {
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') return i + 1;
        if (text[i] == '\\') i += 1;
        if (i >= text.len or !std.ascii.isPrint(text[i])) return null;
    }
    return null;
}

fn isHostname(text: []const u8) bool {
    if (text.len > 253) return false;
    var labels = std.mem.splitScalar(u8, text, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        // Reserved, but for internationalized names, whose prefix has lower case
        if (label.len >= 4 and std.mem.eql(u8, label[2..4], "--") and !std.mem.startsWith(u8, label, "xn")) return false;
    }
    return true;
}

fn isIpv4(text: []const u8) bool {
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| : (count += 1) {
        if (part.len > 3 or (part.len > 1 and part[0] == '0')) return false;
        if (part.len == 0 or (number(part, part.len) orelse return false) > 255) return false;
    }
    return count == 4;
}

fn isIpv6(text: []const u8) bool {
    var rest = text;
    var count: usize = 0;
    // The last two groups can be an IPv4 address.
    const last = if (std.mem.lastIndexOfScalar(u8, text, ':')) |colon| colon + 1 else return false;
    if (std.mem.indexOfScalar(u8, text[last..], '.') != null) {
        if (!isIpv4(text[last..])) return false;
        rest = if (std.mem.endsWith(u8, text[0..last], "::")) text[0..last] else text[0 .. last - 1];
        count = 2;
    }
    // Two colons stand for one group or more.
    if (std.mem.indexOf(u8, rest, "::")) |gap| {
        count += countGroups(rest[0..gap]) orelse return false;
        count += countGroups(rest[gap + 2 ..]) orelse return false;
        return count < 8;
    }
    count += countGroups(rest) orelse return false;
    return count == 8;
}

/// The number of groups of up to four hexadecimal digits
fn countGroups(text: []const u8) ?usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var groups = std.mem.splitScalar(u8, text, ':');
    while (groups.next()) |group| : (count += 1) {
        if (group.len == 0 or group.len > 4) return null;
        for (group) |c| if (!std.ascii.isHex(c)) return null;
    }
    return count;
}

fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

fn isUriReference(text: []const u8, need_scheme: bool) bool {
    var rest = text;
    if (std.mem.indexOfScalar(u8, rest, '#')) |pos| {
        if (!hasOnly(rest[pos + 1 ..], ":@/?")) return false;
        rest = rest[0..pos];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |pos| {
        if (!hasOnly(rest[pos + 1 ..], ":@/?")) return false;
        rest = rest[0..pos];
    }

    // A colon in the first segment ends a scheme.
    const delimiter = std.mem.indexOfAny(u8, rest, ":/");
    if (delimiter != null and rest[delimiter.?] == ':') {
        const scheme = rest[0..delimiter.?];
        if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
        for (scheme) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "+-.", c) == null) return false;
        rest = rest[scheme.len + 1 ..];
    } else if (need_scheme) return false;

    if (std.mem.startsWith(u8, rest, "//")) {
        const end = std.mem.indexOfScalarPos(u8, rest, 2, '/') orelse rest.len;
        if (!isAuthority(rest[2..end])) return false;
        rest = rest[end..];
    }
    return hasOnly(rest, ":@/");
}

fn isAuthority(text: []const u8) bool {
    var host = text;
    if (std.mem.indexOfScalar(u8, host, '@')) |pos| {
        if (!hasOnly(host[0..pos], ":")) return false;
        host = host[pos + 1 ..];
    }
    // The colons of an IP address in brackets are not that of a port.
    const bracket = std.mem.lastIndexOfScalar(u8, host, ']');
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| if (bracket == null or colon > bracket.?) {
        for (host[colon + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
        host = host[0..colon];
    };
    if (host.len < 2 or host[0] != '[') return hasOnly(host, "");
    if (host[host.len - 1] != ']') return false;
    const address = host[1 .. host.len - 1];
    if (!std.ascii.startsWithIgnoreCase(address, "v")) return isIpv6(address);
    // The format of future versions
    const dot = std.mem.indexOfScalar(u8, address, '.') orelse return false;
    if (dot == 1 or dot + 1 == address.len or std.mem.indexOfScalar(u8, address, '%') != null) return false;
    for (address[1..dot]) |c| if (!std.ascii.isHex(c)) return false;
    return hasOnly(address[dot + 1 ..], ":");
}

/// Whether `text` has only characters that need no percent-encoding anywhere in
/// a URI, encoded ones, and those in `extra`.
fn hasOnly(text: []const u8, extra: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => {},
        '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => {},
        '%' => {
            if (text.len - i < 3 or !std.ascii.isHex(text[i + 1]) or !std.ascii.isHex(text[i + 2])) return false;
            i += 2;
        },
        else => |c| if (std.mem.indexOfScalar(u8, extra, c) == null) return false,
    };
    return true;
}

test "SONNY-8483: formats that validate checks" {
    // More cases are in the JSON Schema test suite, see tests/schema_suite.zig.
    const Case = struct { Format, []const []const u8, []const []const u8 };
    const host_253 = "a" ** 63 ++ "." ++ "b" ** 63 ++ "." ++ "c" ** 63 ++ "." ++ "d" ** 61;
    for ([_]Case{
        .{ .@"date-time", &.{ "2024-02-29T23:59:59Z", "2016-12-31t23:59:60z", "0000-01-01T00:00:00.0-23:59" }, &.{ "", "T", "2023-02-29T00:00:00Z", "2024-01-01 00:00:00Z", "2024-01-01T00:00:00", "2024-01-01T" } },
        .{ .date, &.{ "2000-02-29", "9999-12-31" }, &.{ "", "abcd-ef-gh", "1900-02-29", "2024-00-01", "2024-01-00", "2024-13-01", "-024-01-01", "2024-01-01 " } },
        .{ .time, &.{ "00:00:00Z", "23:59:60Z", "12:00:00.5+01:00" }, &.{ "", "00:00:00", "00:00:00.Z", "00:00:00.", "24:00:00Z", "00:00:00+1:00", "00:00:00+01:00Z", "00:00:60Z", "+1:00:00Z" } },
        .{ .email, &.{ "a@b", "a.b+c@d-e.org", "\"a b\\\"@\"@c", "a@[1.2.3.4]", "a@[IPv6:::1]", "a" ** 64 ++ "@b" }, &.{ "", "@", "a@", "@b", "a", "a@b@c", "a..b@c", "a b@c", "\"a@b", "\"a\"b@c", "\"\\", "\"a\\", "a@[", "a@[]", "a@[1.2.3]", "a@[IPv6:1.2.3.4]", "a@-b", "a@b.", "a@b\n", "\"a\nb\"@c", "a" ** 65 ++ "@b" } },
        .{ .hostname, &.{ "a", "1.2.3.4", "a-b.c", "xn--nxasmq6b", host_253 }, &.{ "", ".", "a.", "a..b", "-a", "a-", "a_b", "a b", "ab--c", "\u{e9}", "a" ** 64, host_253 ++ "d" } },
        .{ .ipv4, &.{ "0.0.0.0", "255.255.255.255" }, &.{ "", "1.2.3", "1.2.3.4.5", "1.2.3.256", "1.2.3.04", "1.2.3.", "1.2.3.4 ", "1.2.3.0004", "0x1.2.3.4", "+1.2.3.4" } },
        .{ .ipv6, &.{ "::", "::1", "1::", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8", "1:2:3:4:5:6:1.2.3.4", "::1.2.3.4", "1::1.2.3.4" }, &.{ "", ":", ":::", "1", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7:8::", "1::2::3", ":1:2:3:4:5:6:7:8", "1.2.3.4", ":1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3.4:1", "::g", "::12345", "[::1]", "fe80::1%eth0" } },
        .{ .uri, &.{ "a:", "urn:isbn:1", "mailto:a@b", "http://a", "http://", "file:///a", "http://a:/b", "http://u:p@[::1]:80/a?b?c#d/?", "http://[v1.a:b]/", "a://b%20c" }, &.{ "", "://", ":a", "1a:b", "a b:c", "a:b c", "a:%", "a:%2", "a:%2g", "a:b#c#d", "http://a:b/", "http://a@b@c", "http://[::1", "http://[::g]/", "http://[]/", "http://[v.a]/", "http://[v1.]/", "http://a[b]/", "//a", "a", "a:[", "a:\"", "a:\\", "a:\u{e9}" } },
        .{ .@"uri-reference", &.{ "", "a", "//a/b", "/a:b", "./a:b", "?a:b", "#a:b", "a:b" }, &.{ ":a", "1:a", "%", "a b", "a|b", "//a:b", "#\"" } },
        .{ .uuid, &.{ "00000000-0000-0000-0000-000000000000", "ABCDEF01-2345-6789-abcd-ef0123456789" }, &.{ "", "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz", "00000000-0000-0000-0000-00000000000", "0000000--0000-0000-0000-000000000000", "{00000000-0000-0000-0000-0000000000}" } },
    }) |case| {
        const format, const valid, const invalid = case;
        for (valid) |text| std.testing.expect(matches(format, text)) catch |e| {
            std.debug.print("{t} rejects {s}\n", .{ format, text });
            return e;
        };
        for (invalid) |text| std.testing.expect(!matches(format, text)) catch |e| {
            std.debug.print("{t} accepts {s}\n", .{ format, text });
            return e;
        };
    }
}
