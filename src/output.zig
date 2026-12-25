// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Strings and numbers as all writers of this library write them.
//!
//! `writer` needs the methods `writeAll` and `writeByte`.

const std = @import("std");
const json = @import("json.zig");
const value_mod = @import("value.zig");

pub const StringOptions = struct {
    /// Escape '/' as '\/'
    escape_slash: bool = false,
    /// Escape non-ASCII characters as \uXXXX
    escape_non_ascii: bool = false,
};

/// Write a string with its quotes. Each invalid UTF-8 sequence becomes U+FFFD.
pub fn writeString(writer: anytype, text: []const u8, options: StringOptions) !void {
    try writer.writeByte('"');
    try writeStringContents(writer, text, options);
    try writer.writeByte('"');
}

/// `writeString` without the quotes
pub fn writeStringContents(writer: anytype, text: []const u8, options: StringOptions) !void {
    // Everything before `done` is written.
    var done: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c >= 0x80) {
            const len = sequenceLength(text[i..]);
            if (len != null and !options.escape_non_ascii) {
                i += len.?;
                continue;
            }
            try writer.writeAll(text[done..i]);
            const skipped = len orelse invalidLength(text[i..]);
            const cp = if (len) |n| std.unicode.utf8Decode(text[i..][0..n]) catch unreachable else std.unicode.replacement_character;
            if (options.escape_non_ascii) {
                try writeEscaped(writer, cp);
            } else {
                try writer.writeAll(&std.unicode.replacement_character_utf8);
            }
            i += skipped;
            done = i;
            continue;
        }
        i += 1;
        if (c >= 0x20 and c != '"' and c != '\\' and (c != '/' or !options.escape_slash)) continue;

        try writer.writeAll(text[done .. i - 1]);
        done = i;
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '/' => try writer.writeAll("\\/"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0C => try writer.writeAll("\\f"),
            else => try writeUnit(writer, c),
        }
    }
    try writer.writeAll(text[done..]);
}

/// The length of the valid sequence at the start of `text`
fn sequenceLength(text: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len > text.len or !std.unicode.utf8ValidateSlice(text[0..len])) return null;
    return len;
}

/// How many bytes one U+FFFD replaces: the longest start of a valid sequence,
/// as Unicode recommends ("maximal subpart"), at least one byte.
fn invalidLength(text: []const u8) usize {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    if (text.len < 2) return 1;
    const second = text[1];
    const allowed = switch (text[0]) {
        0xC0, 0xC1, 0xF5...0xFF => false,
        0xE0 => second >= 0xA0 and second <= 0xBF,
        0xED => second >= 0x80 and second <= 0x9F,
        0xF0 => second >= 0x90 and second <= 0xBF,
        0xF4 => second >= 0x80 and second <= 0x8F,
        else => second >= 0x80 and second <= 0xBF,
    };
    if (!allowed) return 1;
    var i: usize = 2;
    while (i < @min(len, text.len) and text[i] & 0xC0 == 0x80) i += 1;
    return i;
}

fn writeEscaped(writer: anytype, cp: u21) !void {
    if (cp <= 0xFFFF) return writeUnit(writer, @intCast(cp));
    // Surrogate pair
    try writeUnit(writer, @intCast(((cp - 0x10000) >> 10) + 0xD800));
    try writeUnit(writer, @intCast(((cp - 0x10000) & 0x3FF) + 0xDC00));
}

fn writeUnit(writer: anytype, unit: u16) !void {
    var buf: [6]u8 = undefined;
    try writer.writeAll(std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{unit}) catch unreachable);
}

/// Write a number: its lexeme if that is JSON, otherwise what it stands for.
/// NaN and the infinities, which JSON does not have, fail.
pub fn writeNumber(writer: anytype, number: json.Number) !void {
    if (value_mod.isNumberLexeme(number.lexeme)) return writer.writeAll(number.lexeme);
    if (number.digits.len == 0) {
        // Only a number built by the caller has "+" and no digits.
        if (std.mem.startsWith(u8, number.lexeme, "+") and value_mod.isNumberLexeme(number.lexeme[1..])) {
            return writer.writeAll(number.lexeme[1..]);
        }
        return error.InvalidNumber;
    }
    for (number.digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidNumber;

    // No digit but the last can be a leading zero.
    const digits = std.mem.trimStart(u8, number.digits[0 .. number.digits.len - 1], "0");
    if (number.sign < 0) try writer.writeByte('-');
    try writer.writeAll(digits);
    try writer.writeByte(number.digits[number.digits.len - 1]);
    if (number.exp10 != 0) {
        var buf: [16]u8 = undefined;
        try writer.writeAll(std.fmt.bufPrint(&buf, "e{d}", .{number.exp10}) catch unreachable);
    }
}

/// Appends to a list; fails only with `OutOfMemory`.
pub const ListWriter = struct {
    allocator: std.mem.Allocator,
    list: *std.ArrayList(u8),

    pub fn writeAll(self: ListWriter, bytes: []const u8) std.mem.Allocator.Error!void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn writeByte(self: ListWriter, byte: u8) std.mem.Allocator.Error!void {
        try self.list.append(self.allocator, byte);
    }
};

fn expectString(expected: []const u8, text: []const u8, options: StringOptions) !void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try writeString(ListWriter{ .allocator = std.testing.allocator, .list = &list }, text, options);
    try std.testing.expectEqualStrings(expected, list.items);
}

test "output: strings" {
    try expectString("\"\"", "", .{});
    try expectString("\"a/\\\"\\\\\\n\\r\\t\\b\\f\\u0001\x7f\"", "a/\"\\\n\r\t\x08\x0c\x01\x7f", .{});
    try expectString("\"\\/\\u00E9\\uD83D\\uDE00\"", "/\u{e9}\u{1f600}", .{ .escape_slash = true, .escape_non_ascii = true });
    // The table of the Unicode standard, chapter 3.9
    try expectString("\"a\u{FFFD}\u{FFFD}\u{FFFD}b\u{FFFD}c\u{FFFD}\u{FFFD}d\"", "a\xF1\x80\x80\xE1\x80\xC2b\x80c\x80\xBFd", .{});
    try expectString("\"\\uFFFD\\uFFFD\\uFFFD\"", "\xED\xA0\x80", .{ .escape_non_ascii = true });
    try expectString("\"\u{FFFD}\"", "\xF0\x9F\x98", .{});
}
