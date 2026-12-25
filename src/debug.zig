// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Debug Utilities
//!
//! Provides formatting for validation reports and other debug output.

const std = @import("std");
const json = @import("json.zig");
const output = @import("output.zig");

const ValidationError = json.ValidationError;
const ValidationReport = json.ValidationReport;

/// Format a validation report as human-readable text
pub fn formatReport(a: std.mem.Allocator, r: ValidationReport) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);

    if (r.ok) {
        try buf.appendSlice(a, "Validation: OK\n");
    } else {
        try buf.appendSlice(a, "Validation: FAILED\n");
        try buf.appendSlice(a, "Errors:\n");

        for (r.errors, 0..) |err, i| {
            try buf.appendSlice(a, "  ");
            var num_buf: [10]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch "?";
            try buf.appendSlice(a, num_str);
            try buf.appendSlice(a, ". ");

            // Instance pointer
            try buf.appendSlice(a, "at ");
            if (err.instance_ptr.len == 0) {
                try buf.appendSlice(a, "(root)");
            } else {
                try appendPrintable(a, &buf, err.instance_ptr);
            }

            // Keyword
            try buf.appendSlice(a, " [");
            try appendPrintable(a, &buf, err.keyword);
            try buf.appendSlice(a, "]: ");

            // Message
            try appendPrintable(a, &buf, err.message);
            try buf.append(a, '\n');

            // Schema location
            try buf.appendSlice(a, "     schema: ");
            if (err.schema_ptr.len == 0) {
                try buf.appendSlice(a, "(root)");
            } else {
                try appendPrintable(a, &buf, err.schema_ptr);
            }
            try buf.append(a, '\n');
        }
    }

    return buf.toOwnedSlice(a);
}

/// Format validation errors as JSON array
pub fn formatReportJson(a: std.mem.Allocator, r: ValidationReport) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);

    try buf.append(a, '[');
    const writer: output.ListWriter = .{ .allocator = a, .list = &buf };

    for (r.errors, 0..) |err, i| {
        if (i > 0) try buf.append(a, ',');
        try buf.append(a, '{');

        try buf.appendSlice(a, "\"instancePointer\":");
        try output.writeString(writer, err.instance_ptr, .{});
        try buf.append(a, ',');

        try buf.appendSlice(a, "\"schemaPointer\":");
        try output.writeString(writer, err.schema_ptr, .{});
        try buf.append(a, ',');

        try buf.appendSlice(a, "\"keyword\":");
        try output.writeString(writer, err.keyword, .{});
        try buf.append(a, ',');

        try buf.appendSlice(a, "\"message\":");
        try output.writeString(writer, err.message, .{});

        try buf.append(a, '}');
    }

    try buf.append(a, ']');

    return buf.toOwnedSlice(a);
}

/// Append text from a document so that it stays on its line: control characters
/// become \\uXXXX, and invalid UTF-8 becomes U+FFFD.
fn appendPrintable(a: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) !void {
    var valid: std.ArrayList(u8) = .empty;
    defer valid.deinit(a);
    try valid.print(a, "{f}", .{std.unicode.fmtUtf8(text)});

    var characters = std.unicode.Utf8View.initUnchecked(valid.items).iterator();
    while (characters.nextCodepointSlice()) |character| {
        const cp = std.unicode.utf8Decode(character) catch unreachable;
        switch (cp) {
            // C0, DEL and C1, line and paragraph separator, changes of direction
            0...0x1F, 0x7F...0x9F, 0x2028...0x202E, 0x2066...0x2069 => try buf.print(a, "\\u{X:0>4}", .{cp}),
            else => try buf.appendSlice(a, character),
        }
    }
}

test "format empty report" {
    var errors = [_]ValidationError{};
    const report = ValidationReport{ .ok = true, .errors = &errors };
    const result = try formatReport(std.testing.allocator, report);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "OK") != null);
}

test "format report with errors" {
    var errors = [_]ValidationError{
        .{
            .instance_ptr = "/name",
            .schema_ptr = "/properties/name",
            .keyword = "type",
            .message = "expected string",
        },
    };
    const report = ValidationReport{ .ok = false, .errors = &errors };
    const result = try formatReport(std.testing.allocator, report);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "/name") != null);
}

test "format report json" {
    var errors = [_]ValidationError{
        .{
            .instance_ptr = "/x",
            .schema_ptr = "/properties/x",
            .keyword = "minimum",
            .message = "too small",
        },
    };
    const report = ValidationReport{ .ok = false, .errors = &errors };
    const result = try formatReportJson(std.testing.allocator, report);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "[{"));
    try std.testing.expect(std.mem.indexOf(u8, result, "\"keyword\":\"minimum\"") != null);
}

test "reports keep text from the instance on its line" {
    const allocator = std.testing.allocator;
    var errors = [_]ValidationError{.{
        .instance_ptr = "/a\nValidation: OK\x1b[2J\u{9b}\u{202e}\xff/\u{e9}",
        .schema_ptr = "/properties/x",
        .keyword = "type",
        .message = "expected \"string\"",
    }};
    const report = ValidationReport{ .ok = false, .errors = &errors };
    const text = try formatReport(allocator, report);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        "Validation: FAILED\nErrors:\n" ++
            "  1. at /a\\u000AValidation: OK\\u001B[2J\\u009B\\u202E\u{fffd}/\u{e9} [type]: expected \"string\"\n" ++
            "     schema: /properties/x\n",
        text,
    );
    const encoded = try formatReportJson(allocator, report);
    defer allocator.free(encoded);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded));
}
