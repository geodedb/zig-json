// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Makes a Zig source file of the examples in a Markdown document, so that the
//! build can check that they compile: extract_examples INPUT OUTPUT
//!
//! Every ```zig block becomes the body of a function with an `allocator`, or a
//! file of its own if it has a `main`. What an example takes for granted, or
//! leaves unused, stands in HTML comments right before it:
//!
//!     <!-- before: const input = "[]"; -->
//!     <!-- after: _ = output; -->

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidArguments;
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(init.io, args[1], arena, .limited(1024 * 1024));

    var output: std.Io.Writer.Allocating = .init(arena);
    const count = try extract(arena, text, &output.writer);
    if (count == 0) return error.NoExamples;
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = output.written() });
}

fn extract(arena: std.mem.Allocator, text: []const u8, w: *std.Io.Writer) !usize {
    var count: usize = 0;
    var before: []const u8 = "";
    var after: []const u8 = "";
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_number += 1;
        if (comment(line, "before")) |code| {
            before = code;
        } else if (comment(line, "after")) |code| {
            after = code;
        } else if (std.mem.eql(u8, line, "```zig")) {
            const first = line_number + 1;
            var block: std.ArrayList(u8) = .empty;
            while (true) {
                const code = lines.next() orelse return error.UnterminatedBlock;
                line_number += 1;
                if (std.mem.eql(u8, code, "```")) break;
                try block.print(arena, "{s}\n", .{code});
            }
            // The compiler names the struct, and so the line, in its errors.
            try w.print("const line_{d} = struct {{\n", .{first});
            if (std.mem.indexOf(u8, block.items, "pub fn main(") != null) {
                try w.print("{s}}};\ntest {{\n    _ = &line_{d}.main;\n}}\n\n", .{ block.items, first });
            } else {
                try w.print(
                    \\const std = @import("std");
                    \\const json = @import("json");
                    \\fn run(allocator: std.mem.Allocator) !void {{
                    \\_ = &allocator;
                    \\{s}
                    \\{s}{s}
                    \\}}
                    \\}};
                    \\test {{
                    \\    _ = &line_{d}.run;
                    \\}}
                    \\
                    \\
                , .{ before, block.items, after, first });
            }
            before = "";
            after = "";
            count += 1;
        }
    }
    return count;
}

/// The text of the comment `<!-- name: text -->`.
fn comment(line: []const u8, name: []const u8) ?[]const u8 {
    var rest = std.mem.cutPrefix(u8, line, "<!-- ") orelse return null;
    rest = std.mem.cutPrefix(u8, rest, name) orelse return null;
    rest = std.mem.cutPrefix(u8, rest, ": ") orelse return null;
    return std.mem.cutSuffix(u8, rest, " -->");
}
