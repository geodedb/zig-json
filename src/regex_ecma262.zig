// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ECMA-262 Regular Expression Engine
//!
//! Implements a subset of ECMA-262 regex for JSON Schema pattern validation.
//! Uses NFA-based execution with configurable step limit.
//!
//! Matching is by Unicode code point, as with the ECMA-262 `u` flag that JSON
//! Schema recommends: `.`, a character class and a quantified literal each
//! consume one code point, never one byte of it. A byte of the input that is
//! not part of a valid UTF-8 sequence counts as one symbol that only `.` and
//! negated classes match.
//!
//! Supported escapes, inside and outside classes: `\d \D \w \W \s \S`,
//! `\t \n \v \f \r \0`, `\cX`, `\xHH`, `\uXXXX` (surrogate pairs combine),
//! `\u{...}`, and a backslash before punctuation; `\b` is a word boundary
//! outside a class and a backspace inside one, `\B` is valid outside only.
//! Constructs the engine cannot execute (backreferences, lookaround, named
//! groups, `\p{...}`) and unknown escapes fail to compile with
//! `error.InvalidPattern`; they are never given another meaning.

const std = @import("std");
const unicode = @import("unicode.zig");

pub const Regex = struct {
    pattern: []const u8,
    compiled: CompiledRegex,

    pub fn compile(pattern: []const u8, a: std.mem.Allocator) error{ InvalidPattern, OutOfMemory }!Regex {
        var work: u64 = std.math.maxInt(u64);
        return compileWithin(pattern, a, a, &work) catch |e| switch (e) {
            error.WorkLimit => unreachable, // `max_compile_work` is reached first
            error.InvalidPattern, error.OutOfMemory => |other| return other,
        };
    }

    /// Like `compile`, but fails with `error.WorkLimit` when `work` is used up:
    /// one for each instruction copied, and one for each four bytes the result
    /// keeps. What is not part of the result is allocated with `scratch`.
    pub fn compileWithin(pattern: []const u8, a: std.mem.Allocator, scratch: std.mem.Allocator, work: *u64) ParseError!Regex {
        const pattern_copy = try a.dupe(u8, pattern);
        errdefer a.free(pattern_copy);
        return .{
            .pattern = pattern_copy,
            .compiled = try compilePattern(pattern, a, scratch, work),
        };
    }

    pub fn match(self: *const Regex, input: []const u8, max_steps: u32) !bool {
        // Prefer an on-stack arena; fall back to the heap only for large programs.
        const n_insts = self.compiled.instructions.len;
        var stack_buf: [scratch_stack_bytes]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        var scratch: Scratch = .{ .a = if (scratchBytes(n_insts) <= scratch_stack_bytes)
            fba.allocator()
        else
            std.heap.page_allocator };
        defer scratch.deinit();
        var budget: Budget = .{ .remaining = max_steps };
        return self.matchWithin(input, &budget, &scratch);
    }

    /// Like `match`, but leaves what is left of the steps in `budget`, and the
    /// memory it needs in `scratch` for the next match, of any pattern.
    pub fn matchWithin(self: *const Regex, input: []const u8, budget: *Budget, scratch: *Scratch) !bool {
        try scratch.reserve(self.compiled.instructions.len);
        return try executeMatch(&self.compiled, input, budget, scratch);
    }

    pub fn deinit(self: *Regex, a: std.mem.Allocator) void {
        a.free(self.pattern);
        self.compiled.deinit(a);
    }
};

const OpCode = enum {
    literal,
    any_char,
    char_class,
    neg_char_class,
    anchor_start,
    anchor_end,
    word_boundary,
    not_word_boundary,
    split,
    jump,
    match_end,
};

/// An inclusive range of symbols: code points, or `invalid_byte_base + byte`
/// for an input byte that is not valid UTF-8.
const Range = [2]u21;

const invalid_byte_base: u21 = 0x110000;
const max_symbol: u21 = invalid_byte_base + 0xFF;

// ECMA-262 CharacterClassEscape sets, sorted so they can be complemented.
const digit_ranges = [_]Range{.{ '0', '9' }};
const word_ranges = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
/// WhiteSpace and LineTerminator: TAB, LF, VT, FF, CR, U+FEFF, category Zs,
/// U+2028 and U+2029.
const space_ranges = [_]Range{
    .{ 0x09, 0x0D },     .{ 0x20, 0x20 },     .{ 0xA0, 0xA0 },     .{ 0x1680, 0x1680 },
    .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F },
    .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF },
};

const Instruction = struct {
    op: OpCode,
    c: u21 = 0,
    /// Borrowed from `CompiledRegex.classes`, so that the copies a bounded
    /// quantifier makes share one class.
    ranges: ?[]const Range = null,
    x: u32 = 0,
    y: u32 = 0,
};

const CompiledRegex = struct {
    instructions: []Instruction,
    /// The ranges of every character class in the pattern.
    classes: []const []const Range,

    pub fn deinit(self: *CompiledRegex, a: std.mem.Allocator) void {
        a.free(self.instructions);
        for (self.classes) |ranges| a.free(ranges);
        a.free(self.classes);
    }
};

/// Upper bound on bounded-repetition expansion (`{n}`, `{n,m}`, `{n,}`).
///
/// Without this cap a pattern such as `"a{1000000000}"` would expand to ~10^9
/// `Instruction` structs (~40 GB) at compile time — a trivial OOM/DoS vector
/// whenever a pattern is attacker-supplied (SEC-0005). Repetitions exceeding
/// this bound are rejected with `error.InvalidPattern`. `{n,}` has no upper
/// limit: it compiles to `n` copies followed by a `*` loop.
const max_repeat: usize = 1000;

/// Hard ceiling on the total number of compiled `Instruction`s in a program
/// (SEC-0025). `max_repeat` caps each individual `{n}` quantifier, but nested
/// bounded quantifiers (and the group support added in the cycle-1 rewrite)
/// multiply at *compile* time: `((a{1000}){1000}){1000}` (~25 bytes) would
/// otherwise expand to ~10^9 instructions (~40 GB) before any match runs. This
/// ceiling is enforced *during* expansion (in `Frag.concat`, which every
/// fragment merge funnels through, plus a final guard in `compilePattern`) so
/// the multiplication is caught early — after at most ~2x this bound of
/// transient allocation — and rejected with `error.InvalidPattern`. The value
/// is generous enough for any realistic schema `pattern` while making the DoS
/// vector cheap to reject.
const max_program_insts: usize = 100_000;

/// Upper bound on the instructions copied while compiling one pattern. Each
/// nesting level copies its content once more, and `(...){0}` discards what it
/// copied, so a program can stay under `max_program_insts` and still cost far
/// more than that to build. Generous for real patterns: a program of the
/// maximum size may be copied 64 times.
const max_compile_work: usize = 64 * max_program_insts;

/// Maximum recursion depth of the recursive-descent parser, counted in nested
/// groups (SEC-0027). `parseAtom` recurses into `parseAlternation` for each
/// `(`; without a bound a pattern such as `"(" ** 100000` overflows the native
/// stack at compile time. Patterns nesting groups beyond this depth are
/// rejected with `error.InvalidPattern`. Mirrors the parser's structural
/// `max_depth` convention.
const max_parse_depth: usize = 256;

/// A fragment of compiled instructions whose `split`/`jump` targets are
/// expressed as absolute indices *within the fragment itself* (0-based). When
/// fragments are concatenated, jump targets are rebased by the destination
/// offset so the final program uses absolute program counters — exactly the
/// layout `executeMatch`/`addState` already expect.
const Frag = struct {
    items: std.ArrayList(Instruction) = .empty,

    fn deinit(self: *Frag, a: std.mem.Allocator) void {
        self.items.deinit(a);
    }

    /// Number of instructions in the fragment as a `u32` (the width of jump and
    /// split targets). QUAL-0040: a checked conversion instead of a bare
    /// `@intCast`, so an over-wide fragment returns `error.InvalidPattern`
    /// rather than panicking. In practice the `max_program_insts` ceiling
    /// rejects long before `u32` could overflow, so the error path is defensive.
    fn len(self: *const Frag) ParseError!u32 {
        return std.math.cast(u32, self.items.items.len) orelse error.InvalidPattern;
    }

    fn append(self: *Frag, a: std.mem.Allocator, inst: Instruction) !void {
        try self.items.append(a, inst);
    }

    /// Append `other`'s instructions, rebasing its internal jump targets by the
    /// current length of `self`. `other` is consumed: it is left empty whether
    /// this succeeds or fails (QUAL-0035), so an `errdefer other.deinit()` in
    /// the caller stays harmless.
    ///
    /// SEC-0025: every fragment merge funnels through here, so this is also the
    /// choke point where the global program-size ceiling is enforced — caught
    /// after each merge before nested bounded quantifiers can multiply away.
    fn concat(self: *Frag, a: std.mem.Allocator, other: *Frag) ParseError!void {
        defer {
            other.deinit(a);
            other.* = .{};
        }
        const base: u32 = try self.len();
        try self.items.ensureUnusedCapacity(a, other.items.items.len);
        for (other.items.items) |inst| {
            var copy = inst;
            switch (copy.op) {
                .split => {
                    copy.x += base;
                    copy.y += base;
                },
                .jump => copy.x += base,
                else => {},
            }
            self.items.appendAssumeCapacity(copy);
        }
        if (self.items.items.len > max_program_insts) return error.InvalidPattern;
    }
};

/// Explicit error set for the recursive-descent parser. An explicit set is
/// required because `parseAtom` -> `parseAlternation` -> ... -> `parseAtom`
/// form a recursion cycle, and inferred error sets cannot resolve a cycle.
const ParseError = error{ InvalidPattern, OutOfMemory, WorkLimit };

const Parser = struct {
    pattern: []const u8,
    pos: usize = 0,
    a: std.mem.Allocator,
    /// Allocates the ranges of the classes, which are part of the result.
    result: std.mem.Allocator,
    /// Current group-nesting recursion depth (SEC-0027). Incremented for each
    /// `(` entered in `parseAtom`; bounded by `max_parse_depth`.
    depth: usize = 0,
    /// Instructions copied so far; bounded by `max_compile_work`.
    work: usize = 0,
    /// What the caller allows for all of its patterns together.
    budget: *u64,
    /// Owns the ranges that instructions refer to until compilation is done.
    classes: std.ArrayList([]const Range) = .empty,

    fn deinit(self: *Parser) void {
        for (self.classes.items) |ranges| self.result.free(ranges);
        self.classes.deinit(self.result);
    }

    fn spend(self: *Parser, n: u64) error{WorkLimit}!void {
        if (n > self.budget.*) return error.WorkLimit;
        self.budget.* -= n;
    }

    /// Append `other` to `dest`, consuming it, within the compile budget.
    fn concat(self: *Parser, dest: *Frag, other: *Frag) ParseError!void {
        self.work += other.items.items.len;
        if (self.work > max_compile_work) return error.InvalidPattern;
        try self.spend(other.items.items.len);
        try dest.concat(self.a, other);
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.pattern.len) return null;
        return self.pattern[self.pos];
    }

    /// alternation := concat ( '|' concat )*
    ///
    fn parseAlternation(self: *Parser) ParseError!Frag {
        var first = try self.parseConcat();
        errdefer first.deinit(self.a);

        if (self.peek() != '|') return first;

        // Assemble left to right, in time linear in the pattern:
        //   split(+1, next)          ; try this branch, else the next one
        //   <branch>
        //   jump(End)
        //   ...
        //   <last branch>            ; needs no split/jump
        //   End:
        var out: Frag = .{};
        errdefer out.deinit(self.a);
        var jumps: std.ArrayList(u32) = .empty;
        defer jumps.deinit(self.a);

        var branch = first;
        first = .{}; // ownership moved into `branch`
        errdefer branch.deinit(self.a);
        while (self.peek() == '|') {
            self.pos += 1; // consume '|'
            const start = try out.len();
            const next = start + 1 + try branch.len() + 1;
            try out.append(self.a, .{ .op = .split, .x = start + 1, .y = next });
            try self.concat(&out, &branch);
            try jumps.append(self.a, try out.len());
            try out.append(self.a, .{ .op = .jump }); // patched below
            branch = try self.parseConcat();
        }
        try self.concat(&out, &branch);

        const end = try out.len();
        for (jumps.items) |idx| out.items.items[idx].x = end;
        return out;
    }

    /// concat := ( quantified )*
    fn parseConcat(self: *Parser) ParseError!Frag {
        var frag: Frag = .{};
        errdefer frag.deinit(self.a);

        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            var atom = try self.parseQuantified();
            errdefer atom.deinit(self.a);
            try self.concat(&frag, &atom);
        }
        return frag;
    }

    /// quantified := atom ( '*' | '+' | '?' | '{' n[,m] '}' )? '?'?
    fn parseQuantified(self: *Parser) ParseError!Frag {
        var atom = try self.parseAtom();
        errdefer atom.deinit(self.a);

        const q = self.peek() orelse return atom;
        switch (q) {
            '*' => {
                self.pos += 1;
                self.skipNonGreedy();
                return try self.applyStar(&atom);
            },
            '+' => {
                self.pos += 1;
                self.skipNonGreedy();
                return try self.applyPlus(&atom);
            },
            '?' => {
                self.pos += 1;
                self.skipNonGreedy();
                return try self.applyOptional(&atom);
            },
            '{' => return try self.applyBounded(&atom),
            else => return atom,
        }
    }

    fn skipNonGreedy(self: *Parser) void {
        // Non-greedy modifier is accepted but treated as greedy (the NFA reports
        // match/no-match, not leftmost-longest captures), preserving prior
        // behavior.
        if (self.peek() == '?') self.pos += 1;
    }

    /// a* -> split(1, end); a ; jump(0)
    fn applyStar(self: *Parser, atom: *Frag) !Frag {
        var out: Frag = .{};
        errdefer out.deinit(self.a);
        const atom_len = try atom.len();
        try out.append(self.a, .{ .op = .split, .x = 1, .y = 1 + atom_len + 1 });
        try self.concat(&out, atom);
        try out.append(self.a, .{ .op = .jump, .x = 0 });
        return out;
    }

    /// a+ -> a ; split(0, end)
    fn applyPlus(self: *Parser, atom: *Frag) !Frag {
        var out: Frag = .{};
        errdefer out.deinit(self.a);
        try self.concat(&out, atom);
        const split_idx = try out.len();
        try out.append(self.a, .{ .op = .split, .x = 0, .y = split_idx + 1 });
        return out;
    }

    /// a? -> split(1, end); a
    fn applyOptional(self: *Parser, atom: *Frag) !Frag {
        var out: Frag = .{};
        errdefer out.deinit(self.a);
        const atom_len = try atom.len();
        try out.append(self.a, .{ .op = .split, .x = 1, .y = 1 + atom_len });
        try self.concat(&out, atom);
        return out;
    }

    /// a{n} / a{n,m} / a{n,} with a hard cap on n and m (SEC-0005).
    fn applyBounded(self: *Parser, atom: *Frag) !Frag {
        // self.pos is at '{'
        self.pos += 1;
        var min: usize = 0;
        var have_min = false;
        while (self.peek()) |d| {
            if (d < '0' or d > '9') break;
            have_min = true;
            min = std.math.mul(usize, min, 10) catch return error.InvalidPattern;
            min = std.math.add(usize, min, d - '0') catch return error.InvalidPattern;
            if (min > max_repeat) return error.InvalidPattern;
            self.pos += 1;
        }

        var max: usize = min;
        var unbounded = false;
        if (self.peek() == ',') {
            self.pos += 1;
            if (self.peek()) |d0| {
                if (d0 >= '0' and d0 <= '9') {
                    max = 0;
                    while (self.peek()) |d| {
                        if (d < '0' or d > '9') break;
                        max = std.math.mul(usize, max, 10) catch return error.InvalidPattern;
                        max = std.math.add(usize, max, d - '0') catch return error.InvalidPattern;
                        if (max > max_repeat) return error.InvalidPattern;
                        self.pos += 1;
                    }
                } else {
                    unbounded = true;
                }
            }
        }

        if (self.peek() == '}') {
            self.pos += 1;
        } else {
            return error.InvalidPattern;
        }
        if (!have_min) return error.InvalidPattern;
        if (max < min) return error.InvalidPattern;
        self.skipNonGreedy();

        var out: Frag = .{};
        errdefer out.deinit(self.a);

        // `min` mandatory copies.
        for (0..min) |_| {
            var copy = try self.cloneFrag(atom);
            errdefer copy.deinit(self.a);
            try self.concat(&out, &copy);
        }

        // `max - min` optional copies: each is split(1, end); <atom>. Leaving
        // one out leaves out the rest, so `end` is that of the whole
        // repetition. Trying the next copy instead would add nothing but a
        // thread for each copy at each position.
        const optional = max - min;
        var splits: std.ArrayList(u32) = .empty;
        defer splits.deinit(self.a);
        try splits.ensureTotalCapacityPrecise(self.a, optional);
        for (0..optional) |_| {
            var copy = try self.cloneFrag(atom);
            errdefer copy.deinit(self.a);
            const split = try out.len();
            splits.appendAssumeCapacity(split);
            try out.append(self.a, .{ .op = .split, .x = split + 1 });
            try self.concat(&out, &copy);
        }
        const end = try out.len();
        for (splits.items) |split| out.items.items[split].y = end;

        // `{n,}`: any number of further copies.
        if (unbounded) {
            var copy = try self.cloneFrag(atom);
            errdefer copy.deinit(self.a);
            var star = try self.applyStar(&copy);
            errdefer star.deinit(self.a);
            try self.concat(&out, &star);
        }

        atom.deinit(self.a);
        return out;
    }

    fn cloneFrag(self: *Parser, src: *const Frag) !Frag {
        return .{ .items = try src.items.clone(self.a) };
    }

    /// atom := '(' alternation ')' | '[' class ']' | '\' escape | '.' | '^'
    ///       | '$' | literal
    fn parseAtom(self: *Parser) ParseError!Frag {
        const c = self.peek() orelse return error.InvalidPattern;
        switch (c) {
            '(' => {
                self.pos += 1;
                // SEC-0027: bound group-nesting recursion so a deeply nested
                // `(((…)))` pattern cannot overflow the native stack at compile
                // time. Checked *before* recursing into `parseAlternation`.
                if (self.depth >= max_parse_depth) return error.InvalidPattern;
                self.depth += 1;
                defer self.depth -= 1;
                // Support (?:...) non-capturing prefix; capture groups are
                // treated as non-capturing (no capture extraction) which is all
                // `pattern`/`patternProperties` validation needs.
                if (self.peek() == '?') {
                    self.pos += 1;
                    if (self.peek() == ':') {
                        self.pos += 1;
                    } else {
                        // Unsupported group flag (lookahead/named); reject.
                        return error.InvalidPattern;
                    }
                }
                var inner = try self.parseAlternation();
                errdefer inner.deinit(self.a);
                if (self.peek() != ')') return error.InvalidPattern;
                self.pos += 1;
                return inner;
            },
            ')' => return error.InvalidPattern,
            '^' => {
                self.pos += 1;
                return try self.single(.{ .op = .anchor_start });
            },
            '$' => {
                self.pos += 1;
                return try self.single(.{ .op = .anchor_end });
            },
            '.' => {
                self.pos += 1;
                return try self.single(.{ .op = .any_char });
            },
            '[' => return try self.parseCharClass(),
            '\\' => return try self.parseEscape(),
            '*', '+', '?' => return error.InvalidPattern, // quantifier with no atom
            // Anything else is a literal. That includes a '{' that does not
            // follow an atom, unless it starts a quantifier (ECMA-262 Annex B).
            '{' => if (self.atBounds())
                return error.InvalidPattern
            else
                return try self.single(.{ .op = .literal, .c = try self.readCodePoint() }),
            else => return try self.single(.{ .op = .literal, .c = try self.readCodePoint() }),
        }
    }

    /// Whether `{n}`, `{n,}` or `{n,m}` comes next.
    fn atBounds(self: *const Parser) bool {
        const rest = self.pattern[self.pos + 1 ..];
        const min_end = std.mem.indexOfNone(u8, rest, "0123456789") orelse return false;
        if (min_end == 0) return false;
        if (rest[min_end] != ',') return rest[min_end] == '}';
        const max = rest[min_end + 1 ..];
        const max_end = std.mem.indexOfNone(u8, max, "0123456789") orelse return false;
        return max[max_end] == '}';
    }

    /// A fragment of one instruction.
    fn single(self: *Parser, inst: Instruction) ParseError!Frag {
        var f: Frag = .{};
        try f.append(self.a, inst);
        return f;
    }

    /// A fragment that matches one symbol in (or, if `negated`, not in) a copy
    /// of `ranges`, which must be sorted and disjoint.
    fn classFrag(self: *Parser, negated: bool, ranges: []const Range) ParseError!Frag {
        try self.spend(@sizeOf([]const Range) / 4 + ranges.len * @sizeOf(Range) / 4);
        try self.classes.ensureUnusedCapacity(self.result, 1);
        const owned = try self.result.dupe(Range, ranges);
        self.classes.appendAssumeCapacity(owned);
        return self.single(.{
            .op = if (negated) .neg_char_class else .char_class,
            .ranges = owned,
        });
    }

    /// Consume one code point of the pattern.
    fn readCodePoint(self: *Parser) ParseError!u21 {
        if (self.pos >= self.pattern.len) return error.InvalidPattern;
        const sym = decodeSymbol(self.pattern, self.pos);
        if (sym.value >= invalid_byte_base) return error.InvalidPattern;
        self.pos += sym.len;
        return sym.value;
    }

    fn parseCharClass(self: *Parser) ParseError!Frag {
        self.pos += 1; // consume '['
        var negated = false;
        if (self.peek() == '^') {
            negated = true;
            self.pos += 1;
        }

        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.a);

        while (true) {
            const c = self.peek() orelse return error.InvalidPattern; // no closing ']'
            if (c == ']') {
                self.pos += 1;
                break;
            }
            const lo = try self.parseClassAtom(&ranges);
            const is_range = self.peek() == '-' and
                self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] != ']';
            if (!is_range) {
                if (lo) |cp| try ranges.append(self.a, .{ cp, cp });
                continue;
            }
            self.pos += 1; // consume '-'
            const hi = try self.parseClassAtom(&ranges);
            if (lo != null and hi != null) {
                if (hi.? < lo.?) return error.InvalidPattern;
                try ranges.append(self.a, .{ lo.?, hi.? });
            } else {
                // A set such as `\w` cannot bound a range; `[\w-.]` is the
                // set, '-' and '.' (ECMA-262 Annex B).
                try ranges.append(self.a, .{ '-', '-' });
                if (lo) |cp| try ranges.append(self.a, .{ cp, cp });
                if (hi) |cp| try ranges.append(self.a, .{ cp, cp });
            }
        }

        return self.classFrag(negated, normalizeRanges(ranges.items));
    }

    /// Parse one class member. Returns its code point; a set escape is added to
    /// `ranges` and returns null.
    fn parseClassAtom(self: *Parser, ranges: *std.ArrayList(Range)) ParseError!?u21 {
        if (self.peek() != '\\') return try self.readCodePoint();
        switch (try self.parseEscapeSequence(true)) {
            .code_point => |cp| return cp,
            .set => |set| {
                if (!set.negated) {
                    try ranges.appendSlice(self.a, set.ranges);
                    return null;
                }
                var next: u21 = 0;
                for (set.ranges) |r| {
                    if (r[0] > next) try ranges.append(self.a, .{ next, r[0] - 1 });
                    next = r[1] + 1;
                }
                try ranges.append(self.a, .{ next, max_symbol });
                return null;
            },
            .word_boundary, .not_word_boundary => return error.InvalidPattern,
        }
    }

    fn parseEscape(self: *Parser) ParseError!Frag {
        return switch (try self.parseEscapeSequence(false)) {
            .code_point => |cp| self.single(.{ .op = .literal, .c = cp }),
            .set => |set| self.classFrag(set.negated, set.ranges),
            .word_boundary => self.single(.{ .op = .word_boundary }),
            .not_word_boundary => self.single(.{ .op = .not_word_boundary }),
        };
    }

    const Escape = union(enum) {
        code_point: u21,
        set: struct { ranges: []const Range, negated: bool },
        word_boundary,
        not_word_boundary,
    };

    /// Parse the escape sequence at `self.pos` (the backslash).
    fn parseEscapeSequence(self: *Parser, in_class: bool) ParseError!Escape {
        self.pos += 1; // consume '\'
        const c = self.peek() orelse return error.InvalidPattern;
        // Backslash before punctuation or a non-ASCII character stands for
        // that character.
        if (!std.ascii.isAlphanumeric(c)) return .{ .code_point = try self.readCodePoint() };
        self.pos += 1;

        switch (c) {
            'd', 'D' => return .{ .set = .{ .ranges = &digit_ranges, .negated = c == 'D' } },
            'w', 'W' => return .{ .set = .{ .ranges = &word_ranges, .negated = c == 'W' } },
            's', 'S' => return .{ .set = .{ .ranges = &space_ranges, .negated = c == 'S' } },
            'b' => return if (in_class) .{ .code_point = 0x08 } else .word_boundary,
            'B' => return if (in_class) error.InvalidPattern else .not_word_boundary,
            't' => return .{ .code_point = '\t' },
            'n' => return .{ .code_point = '\n' },
            'v' => return .{ .code_point = 0x0B },
            'f' => return .{ .code_point = 0x0C },
            'r' => return .{ .code_point = '\r' },
            '0' => {
                // `\0` is NUL; followed by a digit it would be an octal escape.
                if (std.ascii.isDigit(self.peek() orelse 0)) return error.InvalidPattern;
                return .{ .code_point = 0 };
            },
            'c' => {
                const letter = self.peek() orelse return error.InvalidPattern;
                if (!std.ascii.isAlphabetic(letter)) return error.InvalidPattern;
                self.pos += 1;
                return .{ .code_point = letter % 32 };
            },
            'x' => return .{ .code_point = try self.parseHex(2) },
            'u' => return .{ .code_point = try self.parseUnicodeEscape() },
            // Backreferences (`\1`, `\k<n>`), property escapes (`\p`, `\P`) and
            // letters without a meaning in ECMA-262.
            else => return error.InvalidPattern,
        }
    }

    /// Consume exactly `n` (2 or 4) hex digits.
    fn parseHex(self: *Parser, comptime n: usize) ParseError!u21 {
        if (self.pattern.len - self.pos < n) return error.InvalidPattern;
        const digits = self.pattern[self.pos..][0..n];
        const value = (if (n == 2) unicode.parseHex2(digits) else unicode.parseHex4(digits)) orelse
            return error.InvalidPattern;
        self.pos += n;
        return value;
    }

    /// Parse what follows `\u`: `{H...}` or `XXXX`, where a lead and a trail
    /// surrogate form one code point. A lone surrogate is accepted but matches
    /// nothing, since UTF-8 cannot encode it.
    fn parseUnicodeEscape(self: *Parser) ParseError!u21 {
        if (self.peek() == '{') {
            self.pos += 1;
            const start = self.pos;
            var value: u21 = 0;
            while (self.peek()) |d| : (self.pos += 1) {
                const digit = unicode.hexDigitValue(d) orelse break;
                // At most 0x10FFFF * 16 + 15 would overflow u21; check first.
                if (value > 0x10FFFF >> 4) return error.InvalidPattern;
                value = value << 4 | digit;
            }
            if (self.pos == start or self.peek() != '}') return error.InvalidPattern;
            self.pos += 1;
            return value;
        }

        const lead = try self.parseHex(4);
        if (lead < 0xD800 or lead > 0xDBFF) return lead;
        if (!std.mem.startsWith(u8, self.pattern[self.pos..], "\\u")) return lead;
        const after_lead = self.pos;
        self.pos += 2;
        const trail = self.parseHex(4) catch 0;
        if (trail < 0xDC00 or trail > 0xDFFF) {
            self.pos = after_lead; // not a pair: parse it on its own
            return lead;
        }
        return 0x10000 + ((lead - 0xD800) << 10 | (trail - 0xDC00));
    }
};

const Symbol = struct { value: u21, len: usize };

/// Decode the symbol at `pos` (`pos < input.len`).
fn decodeSymbol(input: []const u8, pos: usize) Symbol {
    const first = input[pos];
    if (first < 0x80) return .{ .value = first, .len = 1 };
    const invalid: Symbol = .{ .value = invalid_byte_base + first, .len = 1 };
    const len = unicode.utf8SeqLen(first) catch return invalid;
    if (input.len - pos < len) return invalid;
    const seq = input[pos..][0..len];
    if (!unicode.isValidUtf8Seq(seq)) return invalid;
    return .{ .value = unicode.decodeUtf8(seq) catch return invalid, .len = len };
}

/// ECMA-262 LineTerminator, which `.` does not match.
fn isLineTerminator(symbol: u21) bool {
    return switch (symbol) {
        '\n', '\r', 0x2028, 0x2029 => true,
        else => false,
    };
}

/// `\b`: exactly one side of `sp` is a word character. Word characters are
/// ASCII, so looking at the adjacent bytes is enough.
fn isWordBoundary(input: []const u8, sp: usize) bool {
    const before = sp > 0 and matchCharClass(input[sp - 1], &word_ranges);
    const after = sp < input.len and matchCharClass(input[sp], &word_ranges);
    return before != after;
}

fn compilePattern(pattern: []const u8, a: std.mem.Allocator, scratch: std.mem.Allocator, work: *u64) ParseError!CompiledRegex {
    var parser: Parser = .{ .pattern = pattern, .a = scratch, .result = a, .budget = work };
    defer parser.deinit();
    var frag = try parser.parseAlternation();
    defer frag.deinit(scratch);

    // A leftover ')' (or any unconsumed input) means an unbalanced group.
    if (parser.pos != pattern.len) return error.InvalidPattern;

    // SEC-0025: final guard on total program size. `Frag.concat` enforces the
    // ceiling during every merge; this catches any single-fragment program that
    // never went through a `concat` (and documents the invariant at the seam).
    if (frag.items.items.len > max_program_insts) return error.InvalidPattern;

    try frag.items.append(scratch, .{ .op = .match_end });
    try parser.spend(frag.items.items.len * @sizeOf(Instruction) / 4);

    const instructions = try a.dupe(Instruction, frag.items.items);
    errdefer a.free(instructions);
    return .{ .instructions = instructions, .classes = try parser.classes.toOwnedSlice(a) };
}

/// Size of the on-stack scratch buffer `executeMatch` uses for its NFA work
/// lists (PERF-0010). Programs whose scratch fits here are matched with **zero**
/// heap allocations — the schema hot path (short keys/patterns) stays on the
/// stack instead of paying ~5 `page_allocator` (mmap-class) round-trips per
/// `match()` call. Larger programs transparently fall back to `page_allocator`.
const scratch_stack_bytes: usize = 16 * 1024;

/// Worst-case scratch bytes for a program of `n_insts` instructions: one `u32`
/// mark per instruction plus three `u32` work lists capped at `2n+2`, `n+1`,
/// `n+1`. Includes slack for `FixedBufferAllocator` alignment
/// padding so the "fits on stack" decision never under-counts.
fn scratchBytes(n_insts: usize) usize {
    return (n_insts + (2 * n_insts + 2) + (n_insts + 1) + (n_insts + 1)) * @sizeOf(u32) + 64;
}

/// Single-pass Thompson/Pike NFA matcher (SEC-0008).
///
/// Previously the engine ran a fresh NFA simulation from every start offset,
/// each with its own `max_steps` budget — total work up to `(n+1) * max_steps`.
/// This version scans the input left-to-right exactly once and seeds a fresh
/// start thread at each position (so unanchored patterns still match anywhere),
/// while a *single global* step counter bounds total work across all start
/// positions. Exceeding `budget` returns `error.RegexLimit`.
///
/// PERF-0010: scratch is sized once and drawn from an on-stack
/// `FixedBufferAllocator` when it fits (the common short-pattern case), removing
/// the per-call `page_allocator` syscalls entirely; the work lists are reserved
/// to their provable upper bounds so the matcher never reallocates mid-scan.
/// When the program begins with an `anchor_start` the per-byte start re-seed is
/// skipped — for a `^…`-anchored pattern that re-seeded thread always dies at
/// the `anchor_start` guard (`sp != 0`), so skipping it is behavior-preserving
/// while eliminating O(n) dead-thread epsilon closures.
fn executeMatch(compiled: *const CompiledRegex, input: []const u8, budget: *Budget, scratch: *Scratch) !bool {
    const n_insts = compiled.instructions.len;
    const a = scratch.a;
    const marks = scratch.marks.items;
    const work = &scratch.work;
    const current = &scratch.current;
    const next = &scratch.next;
    current.clearRetainingCapacity();
    var generation = scratch.nextGeneration();

    // A `^`-anchored program can only start a thread at position 0, so the
    // per-byte start re-seed is dead work and is skipped (PERF-0010).
    const anchored = n_insts > 0 and compiled.instructions[0].op == .anchor_start;

    // Seed the start thread at position 0.
    try addState(compiled, a, current, marks, generation, work, 0, 0, input, budget);

    var sp: usize = 0;
    while (true) {
        // Any thread parked on match_end is an accept.
        for (current.items) |pc| {
            if (compiled.instructions[pc].op == .match_end) return true;
        }

        if (sp >= input.len) return false;
        // No thread left, and an anchored program starts no new one.
        if (anchored and current.items.len == 0) return false;

        next.clearRetainingCapacity();
        generation = scratch.nextGeneration();

        const sym = decodeSymbol(input, sp);
        const c = sym.value;
        for (current.items) |pc| {
            try budget.spend();
            const inst = compiled.instructions[pc];
            switch (inst.op) {
                .literal => {
                    if (c == inst.c) {
                        try addState(compiled, a, next, marks, generation, work, pc + 1, sp + sym.len, input, budget);
                    }
                },
                .any_char => {
                    if (!isLineTerminator(c)) {
                        try addState(compiled, a, next, marks, generation, work, pc + 1, sp + sym.len, input, budget);
                    }
                },
                .char_class => {
                    if (matchCharClass(c, inst.ranges.?)) {
                        try addState(compiled, a, next, marks, generation, work, pc + 1, sp + sym.len, input, budget);
                    }
                },
                .neg_char_class => {
                    if (!matchCharClass(c, inst.ranges.?)) {
                        try addState(compiled, a, next, marks, generation, work, pc + 1, sp + sym.len, input, budget);
                    }
                },
                else => {},
            }
        }

        // Seed a fresh start thread at the next position so an unanchored
        // pattern can begin matching at any offset. For `^`-anchored programs
        // this thread always dies at the `anchor_start` guard, so skip it.
        if (!anchored) {
            try addState(compiled, a, next, marks, generation, work, 0, sp + sym.len, input, budget);
        }

        std.mem.swap(std.ArrayList(u32), current, next);

        sp += sym.len;
    }
}

/// Memory for matching, kept from one match to the next so that a match costs no
/// more than its steps, however large the program is.
pub const Scratch = struct {
    a: std.mem.Allocator,
    /// marks[pc] == generation: `pc` is already in the list being built. Each
    /// input position is a new generation, so nothing has to be cleared; that
    /// cost was proportional to the program and not covered by the budget.
    marks: std.ArrayList(u32) = .empty,
    generation: u32 = 0,
    work: std.ArrayList(u32) = .empty,
    current: std.ArrayList(u32) = .empty,
    next: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *Scratch) void {
        self.next.deinit(self.a);
        self.current.deinit(self.a);
        self.work.deinit(self.a);
        self.marks.deinit(self.a);
    }

    /// Make room for a program of `n_insts` instructions.
    fn reserve(self: *Scratch, n_insts: usize) !void {
        if (n_insts <= self.marks.items.len) return;
        // The new marks are below any generation to come.
        try self.marks.ensureTotalCapacityPrecise(self.a, n_insts);
        try self.work.ensureTotalCapacityPrecise(self.a, 2 * n_insts + 2);
        try self.current.ensureTotalCapacityPrecise(self.a, n_insts + 1);
        try self.next.ensureTotalCapacityPrecise(self.a, n_insts + 1);
        self.marks.appendNTimesAssumeCapacity(0, n_insts - self.marks.items.len);
    }

    fn nextGeneration(self: *Scratch) u32 {
        if (self.generation == std.math.maxInt(u32)) {
            @memset(self.marks.items, 0);
            self.generation = 0;
        }
        self.generation += 1;
        return self.generation;
    }
};

/// Shared, mutable step budget for a single `match()` call, across every start
/// position.
pub const Budget = struct {
    remaining: u32,

    fn spend(self: *Budget) !void {
        if (self.remaining == 0) return error.RegexLimit;
        self.remaining -= 1;
    }
};

fn addState(
    compiled: *const CompiledRegex,
    a: std.mem.Allocator,
    list: *std.ArrayList(u32),
    marks: []u32,
    generation: u32,
    work: *std.ArrayList(u32),
    pc: u32,
    sp: usize,
    input: []const u8,
    budget: *Budget,
) !void {
    work.clearRetainingCapacity();
    try work.append(a, pc);

    while (work.items.len > 0) {
        // Each epsilon-closure expansion costs one unit of the global budget so
        // that pathological alternation/quantifier nests cannot run unbounded.
        try budget.spend();

        const cur_pc = work.items[work.items.len - 1];
        work.items.len -= 1;
        if (cur_pc >= compiled.instructions.len) continue;
        if (marks[cur_pc] == generation) continue;
        marks[cur_pc] = generation;

        const inst = compiled.instructions[cur_pc];
        switch (inst.op) {
            .split => {
                try work.append(a, inst.x);
                try work.append(a, inst.y);
            },
            .jump => {
                try work.append(a, inst.x);
            },
            .anchor_start => {
                if (sp == 0) {
                    try work.append(a, cur_pc + 1);
                }
            },
            .anchor_end => {
                if (sp == input.len) {
                    try work.append(a, cur_pc + 1);
                }
            },
            .word_boundary, .not_word_boundary => {
                if (isWordBoundary(input, sp) == (inst.op == .word_boundary)) {
                    try work.append(a, cur_pc + 1);
                }
            },
            else => {
                try list.append(a, cur_pc);
            },
        }
    }
}

/// Sort `ranges` and join those that overlap or touch, in place.
fn normalizeRanges(ranges: []Range) []Range {
    if (ranges.len == 0) return ranges;
    std.mem.sort(Range, ranges, {}, struct {
        fn lessThan(_: void, lhs: Range, rhs: Range) bool {
            return lhs[0] < rhs[0];
        }
    }.lessThan);
    var last: usize = 0;
    for (ranges[1..]) |r| {
        if (r[0] <= ranges[last][1] + 1) {
            ranges[last][1] = @max(ranges[last][1], r[1]);
        } else {
            last += 1;
            ranges[last] = r;
        }
    }
    return ranges[0 .. last + 1];
}

/// Binary search in sorted, disjoint `ranges`: one matcher step must not cost
/// more because the class is long.
fn matchCharClass(c: u21, ranges: []const Range) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (c < ranges[mid][0]) {
            hi = mid;
        } else if (c > ranges[mid][1]) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

test "regex literal" {
    var re = try Regex.compile("abc", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abc", 10000));
    try std.testing.expect(try re.match("xabcy", 10000));
    try std.testing.expect(!try re.match("ab", 10000));
}

test "regex anchor" {
    var re = try Regex.compile("^abc$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abc", 10000));
    try std.testing.expect(!try re.match("xabc", 10000));
    try std.testing.expect(!try re.match("abcx", 10000));
}

test "regex char class" {
    var re = try Regex.compile("[a-z]+", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abc", 10000));
    try std.testing.expect(!try re.match("123", 10000));
}

test "regex negated class" {
    var re = try Regex.compile("[^0-9]+", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abc", 10000));
}

test "regex quantifier star" {
    var re = try Regex.compile("a*", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("", 10000));
    try std.testing.expect(try re.match("a", 10000));
    try std.testing.expect(try re.match("aaa", 10000));
}

test "regex quantifier plus" {
    var re = try Regex.compile("a+", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(!try re.match("", 10000));
    try std.testing.expect(try re.match("a", 10000));
    try std.testing.expect(try re.match("aaa", 10000));
}

test "regex quantifier question" {
    var re = try Regex.compile("a?b", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("b", 10000));
    try std.testing.expect(try re.match("ab", 10000));
}

test "regex digit class" {
    var re = try Regex.compile("\\d+", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("123", 10000));
    try std.testing.expect(!try re.match("abc", 10000));
}

test "regex email pattern" {
    var re = try Regex.compile("^[a-zA-Z0-9]+@[a-zA-Z0-9]+\\.[a-zA-Z]+$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("test@example.com", 10000));
    try std.testing.expect(!try re.match("invalid", 10000));
}

// ---------------------------------------------------------------------------
// GAP-0002: alternation `|` and grouping `(...)` must work.
// ---------------------------------------------------------------------------

test "regex alternation in group (GAP-0002)" {
    var re = try Regex.compile("^(cat|dog)$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("cat", 10000));
    try std.testing.expect(try re.match("dog", 10000));
    try std.testing.expect(!try re.match("cow", 10000));
    try std.testing.expect(!try re.match("catdog", 10000));
}

test "regex multiple groups with alternation (GAP-0002)" {
    var re = try Regex.compile("^(a|b)(c|d)$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("ac", 10000));
    try std.testing.expect(try re.match("ad", 10000));
    try std.testing.expect(try re.match("bc", 10000));
    try std.testing.expect(try re.match("bd", 10000));
    try std.testing.expect(!try re.match("aa", 10000));
    try std.testing.expect(!try re.match("a", 10000));
}

test "regex nested groups with quantifier (GAP-0002)" {
    var re = try Regex.compile("^((ab)|(cd))+$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("ab", 10000));
    try std.testing.expect(try re.match("cd", 10000));
    try std.testing.expect(try re.match("abcdab", 10000));
    try std.testing.expect(!try re.match("abx", 10000));
    try std.testing.expect(!try re.match("", 10000));
}

test "regex unanchored alternation found in string (GAP-0002)" {
    var re = try Regex.compile("cat|dog", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("I have a dog", 10000));
    try std.testing.expect(try re.match("the cat sat", 10000));
    try std.testing.expect(!try re.match("I have a fish", 10000));
}

test "regex group quantifier applies to whole group (GAP-0002)" {
    var re = try Regex.compile("^(ab)+$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("ab", 10000));
    try std.testing.expect(try re.match("abab", 10000));
    try std.testing.expect(!try re.match("aba", 10000));
    try std.testing.expect(!try re.match("a", 10000));
}

test "regex literal before alternation group (GAP-0002)" {
    var re = try Regex.compile("a(bc|de)f", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abcf", 10000));
    try std.testing.expect(try re.match("adef", 10000));
    try std.testing.expect(!try re.match("abf", 10000));
    try std.testing.expect(!try re.match("abcdef", 10000));
}

test "regex non-capturing group prefix (GAP-0002)" {
    var re = try Regex.compile("^(?:cat|dog)s$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("cats", 10000));
    try std.testing.expect(try re.match("dogs", 10000));
    try std.testing.expect(!try re.match("cat", 10000));
}

test "regex unbalanced group rejected (GAP-0002)" {
    try std.testing.expectError(error.InvalidPattern, Regex.compile("(ab", std.testing.allocator));
    try std.testing.expectError(error.InvalidPattern, Regex.compile("ab)", std.testing.allocator));
}

test "regex alternation with quantifier inside group (GAP-0002)" {
    var re = try Regex.compile("^(a|b|c){2,3}$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("ab", 10000));
    try std.testing.expect(try re.match("abc", 10000));
    try std.testing.expect(!try re.match("a", 10000));
    try std.testing.expect(!try re.match("abca", 10000));
}

// ---------------------------------------------------------------------------
// SEC-0005: bounded repetition {n} / {n,m} must be capped.
// ---------------------------------------------------------------------------

test "regex bounded repetition exact cap (SEC-0005)" {
    try std.testing.expectError(error.InvalidPattern, Regex.compile("a{1000000000}", std.testing.allocator));
    try std.testing.expectError(error.InvalidPattern, Regex.compile("a{0,1000000000}", std.testing.allocator));
}

test "regex bounded repetition exact still works (SEC-0005)" {
    var re = try Regex.compile("a{5}", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("aaaaa", 10000));
    try std.testing.expect(!try re.match("aaaa", 10000));
}

test "regex bounded repetition range still works (SEC-0005)" {
    var re = try Regex.compile("a{2,4}", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("aa", 10000));
    try std.testing.expect(try re.match("aaaa", 10000));
    try std.testing.expect(!try re.match("a", 10000));
}

// ---------------------------------------------------------------------------
// SEC-0008: step budget is GLOBAL across start positions.
// ---------------------------------------------------------------------------

test "regex global step budget across start positions (SEC-0008)" {
    // An *unanchored* pattern that never matches against a long input. Because
    // it is unanchored, a fresh start thread is legitimately seeded at every
    // offset (this is exactly the "across start positions" the budget must
    // bound). With a per-start budget the total work would be ~ (n+1) *
    // max_steps and each restart would return false; with a single global
    // budget the total work is bounded by max_steps, so a small budget is
    // exhausted across the start positions and surfaces error.RegexLimit.
    //
    // NB: an anchored `^zzzzz$` would (correctly) return `false` here — its
    // per-byte re-seed is dead work and is skipped (PERF-0010), so it consumes
    // no budget past position 0. The global-budget guarantee is what this test
    // pins, and it is the unanchored case that exercises multiple start threads.
    var re = try Regex.compile("zzzzz", std.testing.allocator);
    defer re.deinit(std.testing.allocator);

    var buf: [10000]u8 = undefined;
    @memset(&buf, 'a');

    // A budget far smaller than the input length: a per-start design would
    // restart the budget at every offset and still return false; a global
    // budget is consumed once and surfaces error.RegexLimit.
    try std.testing.expectError(error.RegexLimit, re.match(&buf, 100));
}

test "regex global budget allows short matches (SEC-0008)" {
    // A genuinely matching short input must still succeed under a modest budget.
    var re = try Regex.compile("^a+$", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("aaa", 10000));
}

// ---------------------------------------------------------------------------
// SEC-0025: nested bounded quantifiers must not multiply into a giant program.
// A total-instruction ceiling rejects the multiplication early, in O(1) memory.
// ---------------------------------------------------------------------------

test "regex nested bounded quantifier total cap (SEC-0025)" {
    // ((a{1000}){1000}){1000} would expand to ~10^9 instructions without a
    // global ceiling. It must be rejected quickly (the second nesting level
    // already exceeds max_program_insts) without a giant allocation.
    try std.testing.expectError(
        error.InvalidPattern,
        Regex.compile("(((a{1000}){1000}){1000})", std.testing.allocator),
    );
    // Two-level amplifier is rejected too.
    try std.testing.expectError(
        error.InvalidPattern,
        Regex.compile("((a{1000}){1000})", std.testing.allocator),
    );
}

test "regex bounded nesting within cap still compiles and matches (SEC-0025)" {
    // (a{50}){50} = 2500 instructions, comfortably under the ceiling. Anchored
    // so the match is a single O(n) literal chain (an unanchored all-`a` input
    // would seed O(n) parallel start threads — O(n^2) work — which is a property
    // of the matcher, not of the compile-time ceiling this test pins).
    {
        var re = try Regex.compile("^(a{50}){50}$", std.testing.allocator);
        defer re.deinit(std.testing.allocator);
        var buf: [2500]u8 = undefined;
        @memset(&buf, 'a');
        try std.testing.expect(try re.match(&buf, 1_000_000));
        try std.testing.expect(!try re.match("a", 1_000_000));
    }
    // Plain a{5} is unaffected by the ceiling.
    {
        var re = try Regex.compile("a{5}", std.testing.allocator);
        defer re.deinit(std.testing.allocator);
        try std.testing.expect(try re.match("aaaaa", 10000));
        try std.testing.expect(!try re.match("aaaa", 10000));
    }
    // A quantified alternation group still compiles and matches.
    {
        var re = try Regex.compile("^(ab|cd){3}$", std.testing.allocator);
        defer re.deinit(std.testing.allocator);
        try std.testing.expect(try re.match("ababab", 10000));
        try std.testing.expect(try re.match("abcdab", 10000));
        try std.testing.expect(try re.match("cdcdcd", 10000));
        try std.testing.expect(!try re.match("abab", 10000));
        try std.testing.expect(!try re.match("ab", 10000));
    }
}

// ---------------------------------------------------------------------------
// SEC-0027: the recursive-descent parser must bound group-nesting depth so a
// deeply nested pattern returns error.InvalidPattern instead of crashing.
// ---------------------------------------------------------------------------

test "regex deep group nesting rejected (SEC-0027)" {
    const a = std.testing.allocator;
    const n = 100_000;
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(a);
    try pattern.appendNTimes(a, '(', n);
    try pattern.append(a, 'a');
    try pattern.appendNTimes(a, ')', n);
    try std.testing.expectError(error.InvalidPattern, Regex.compile(pattern.items, a));
}

test "regex modest group nesting still compiles (SEC-0027)" {
    // Nesting within the depth bound must still work.
    var re = try Regex.compile("(((((abc)))))", std.testing.allocator);
    defer re.deinit(std.testing.allocator);
    try std.testing.expect(try re.match("abc", 10000));
    try std.testing.expect(!try re.match("abx", 10000));
}

// ---------------------------------------------------------------------------
// QUAL-0035: parseAlternation must not leak moved-out fragments on a mid-build
// OOM. Drive a FailingAllocator across every allocation index and require a
// clean OutOfMemory (or success) with no leaks under the checking allocator.
// ---------------------------------------------------------------------------

test "regex alternation compile is leak-clean under OOM (QUAL-0035)" {
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const a = failing.allocator();
        if (Regex.compile("a|b|c|de|fg", a)) |re_const| {
            var re = re_const;
            re.deinit(a);
            // Once compilation succeeds for a given budget, larger budgets also
            // succeed — nothing more to probe.
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        // std.testing.allocator (wrapped by FailingAllocator) panics on leak,
        // so reaching here means the failed compile freed every fragment.
    }
}

// ---------------------------------------------------------------------------
// PERF-0010 regression guard: the scratch-reuse + anchored-re-seed-skip changes
// must be exactly behavior-preserving across anchored, unanchored, alternation,
// grouped, and quantified patterns.
// ---------------------------------------------------------------------------

test "regex behavior preserved after scratch/reseed changes (PERF-0010)" {
    const Case = struct {
        pattern: []const u8,
        input: []const u8,
        want: bool,
    };
    const cases = [_]Case{
        // Anchored (start re-seed is skipped).
        .{ .pattern = "^abc$", .input = "abc", .want = true },
        .{ .pattern = "^abc$", .input = "xabc", .want = false },
        .{ .pattern = "^abc$", .input = "abcx", .want = false },
        .{ .pattern = "^[a-z]+$", .input = "hello", .want = true },
        .{ .pattern = "^[a-z]+$", .input = "Hello", .want = false },
        .{ .pattern = "^a+$", .input = "aaaa", .want = true },
        .{ .pattern = "^(cat|dog)$", .input = "dog", .want = true },
        .{ .pattern = "^(cat|dog)$", .input = "cow", .want = false },
        .{ .pattern = "^(ab)+$", .input = "ababab", .want = true },
        .{ .pattern = "^(ab)+$", .input = "aba", .want = false },
        .{ .pattern = "^(a|b|c){2,3}$", .input = "abc", .want = true },
        .{ .pattern = "^(a|b|c){2,3}$", .input = "abca", .want = false },
        // Unanchored (start re-seed stays active).
        .{ .pattern = "abc", .input = "xxabcyy", .want = true },
        .{ .pattern = "abc", .input = "xxabxyy", .want = false },
        .{ .pattern = "cat|dog", .input = "I have a dog", .want = true },
        .{ .pattern = "cat|dog", .input = "I have a fish", .want = false },
        .{ .pattern = "a(bc|de)f", .input = "zzadefzz", .want = true },
        .{ .pattern = "\\d+", .input = "abc123", .want = true },
        .{ .pattern = "\\d+", .input = "abcdef", .want = false },
        // Anchored-at-start only / anchored-at-end only.
        .{ .pattern = "^foo", .input = "foobar", .want = true },
        .{ .pattern = "^foo", .input = "barfoo", .want = false },
        .{ .pattern = "bar$", .input = "foobar", .want = true },
        .{ .pattern = "bar$", .input = "barfoo", .want = false },
        // A program with no instructions but match_end (empty pattern).
        .{ .pattern = "", .input = "anything", .want = true },
    };
    for (cases) |case| {
        var re = try Regex.compile(case.pattern, std.testing.allocator);
        defer re.deinit(std.testing.allocator);
        const got = try re.match(case.input, 100_000);
        std.testing.expectEqual(case.want, got) catch |err| {
            std.debug.print("pattern={s} input={s} want={} got={}\n", .{ case.pattern, case.input, case.want, got });
            return err;
        };
    }
}

// ---------------------------------------------------------------------------
// SONNY-8483: escapes mean what ECMA-262 says, inside and outside classes, and
// a construct the engine cannot execute does not compile.
// ---------------------------------------------------------------------------

const EscapeCase = struct { pattern: []const u8, input: []const u8, want: bool };

/// Check every case and report all that differ, so one run shows them all.
fn expectMatches(cases: []const EscapeCase) !void {
    var wrong: usize = 0;
    for (cases) |case| {
        var re = Regex.compile(case.pattern, std.testing.allocator) catch |err| {
            std.debug.print("pattern={s}: {s}\n", .{ case.pattern, @errorName(err) });
            wrong += 1;
            continue;
        };
        defer re.deinit(std.testing.allocator);
        const got = try re.match(case.input, 1_000_000);
        if (got == case.want) continue;
        std.debug.print("pattern={s} input={f} want={} got={}\n", .{
            case.pattern, std.zig.fmtString(case.input), case.want, got,
        });
        wrong += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "SONNY-8483: escapes inside character classes" {
    try expectMatches(&.{
        .{ .pattern = "^[^\\s<>]+$", .input = "a b", .want = false },
        .{ .pattern = "^[^\\s<>]+$", .input = "ab", .want = true },
        .{ .pattern = "^[^\\s<>]+$", .input = "s", .want = true },
        .{ .pattern = "^[\\d]+$", .input = "42", .want = true },
        .{ .pattern = "^[\\d]+$", .input = "d", .want = false },
        .{ .pattern = "^[\\d]+$", .input = "\\", .want = false },
        .{ .pattern = "^[\\D]$", .input = "x", .want = true },
        .{ .pattern = "^[\\D]$", .input = "7", .want = false },
        .{ .pattern = "^[^\\D]$", .input = "7", .want = true },
        .{ .pattern = "^[^\\D]$", .input = "x", .want = false },
        .{ .pattern = "^[\\s\\S]$", .input = "\n", .want = true },
        .{ .pattern = "^[\\w.-]+$", .input = "a_1.b-c", .want = true },
        .{ .pattern = "^[\\w-.]+$", .input = "a-b.c", .want = true },
        .{ .pattern = "^[\\w-.]+$", .input = "a,b", .want = false },
        .{ .pattern = "^[\\]]$", .input = "]", .want = true },
        .{ .pattern = "^[\\]]$", .input = "\\", .want = false },
        .{ .pattern = "^[a\\-z]$", .input = "-", .want = true },
        .{ .pattern = "^[a\\-z]$", .input = "m", .want = false },
        .{ .pattern = "^[\\b]$", .input = "\x08", .want = true },
        .{ .pattern = "^[\\b]$", .input = "b", .want = false },
        .{ .pattern = "^[\\t\\n\\v\\f\\r\\0]{6}$", .input = "\t\n\x0b\x0c\r\x00", .want = true },
        .{ .pattern = "^[\\x41-\\x43]+$", .input = "ABC", .want = true },
        .{ .pattern = "^[\\x41-\\x43]+$", .input = "D", .want = false },
        .{ .pattern = "^[\\u0041-\\u0043]+$", .input = "ABC", .want = true },
        .{ .pattern = "^[\\u{1F600}-\\u{1F64F}]$", .input = "\u{1F601}", .want = true },
        .{ .pattern = "^[\\uD83D\\uDE00]$", .input = "\u{1F600}", .want = true },
        .{ .pattern = "^[\\cA]$", .input = "\x01", .want = true },
        .{ .pattern = "^[]$", .input = "a", .want = false },
        .{ .pattern = "^[^]$", .input = "\n", .want = true },
    });
}

test "SONNY-8483: escapes outside character classes" {
    try expectMatches(&.{
        .{ .pattern = "\\bcat\\b", .input = "a cat sat", .want = true },
        .{ .pattern = "\\bcat\\b", .input = "cat", .want = true },
        .{ .pattern = "\\bcat\\b", .input = "concat", .want = false },
        .{ .pattern = "\\bcat\\b", .input = "bcatb", .want = false },
        .{ .pattern = "\\Bcat", .input = "concat", .want = true },
        .{ .pattern = "\\Bcat", .input = "cat", .want = false },
        .{ .pattern = "\\b", .input = "", .want = false },
        .{ .pattern = "\\B", .input = "", .want = true },
        .{ .pattern = "^\\x41\\u0042\\u{43}$", .input = "ABC", .want = true },
        .{ .pattern = "^\\x41$", .input = "x41", .want = false },
        .{ .pattern = "^\\u00e9$", .input = "\u{e9}", .want = true },
        .{ .pattern = "^\\uD83D\\uDE00$", .input = "\u{1F600}", .want = true },
        .{ .pattern = "^\\v\\f\\0$", .input = "\x0b\x0c\x00", .want = true },
        .{ .pattern = "^\\v$", .input = "v", .want = false },
        .{ .pattern = "^\\cJ\\cj$", .input = "\n\n", .want = true },
        .{ .pattern = "^\\/\\.\\-\\@$", .input = "/.-@", .want = true },
        .{ .pattern = "\\uD83D", .input = "\u{1F600}", .want = false },
    });
}

test "SONNY-8483: \\s is ECMA-262 WhiteSpace and LineTerminator" {
    const spaces = [_][]const u8{
        "\t",       "\n",       "\x0b",     "\x0c",     "\r",       " ",        "\u{a0}",
        "\u{1680}", "\u{2000}", "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}",
        "\u{3000}", "\u{feff}",
    };
    for (spaces) |space| {
        try expectMatches(&.{
            .{ .pattern = "^\\s$", .input = space, .want = true },
            .{ .pattern = "\\S", .input = space, .want = false },
            .{ .pattern = "^[\\s]$", .input = space, .want = true },
        });
    }
    for ([_][]const u8{ "a", "\x08", "\x85", "\u{180e}", "\u{200b}" }) |other| {
        try expectMatches(&.{.{ .pattern = "\\s", .input = other, .want = false }});
    }
}

test "SONNY-8483: matching is by code point" {
    try expectMatches(&.{
        .{ .pattern = "^.$", .input = "\u{e9}", .want = true },
        .{ .pattern = "^.$", .input = "\u{1F600}", .want = true },
        .{ .pattern = "^.$", .input = "\u{e9}\u{e9}", .want = false },
        .{ .pattern = "^.$", .input = "\r", .want = false },
        .{ .pattern = "^.$", .input = "\u{2028}", .want = false },
        .{ .pattern = "^[\u{e0}-\u{ff}]$", .input = "\u{e9}", .want = true },
        .{ .pattern = "^[\u{e9}]$", .input = "\u{ea}", .want = false },
        .{ .pattern = "^[^a]$", .input = "\u{e9}", .want = true },
        .{ .pattern = "^\u{e9}+$", .input = "\u{e9}\u{e9}", .want = true },
        .{ .pattern = "^\\W$", .input = "\u{e9}", .want = true },
        // Not valid UTF-8: one symbol per byte, in no positive class.
        .{ .pattern = "^.$", .input = "\xff", .want = true },
        .{ .pattern = "^[^a]$", .input = "\xff", .want = true },
        .{ .pattern = "^[\\D]$", .input = "\xff", .want = true },
        .{ .pattern = "[\\u0000-\\u{10FFFF}]", .input = "\xff", .want = false },
    });
}

test "SONNY-8483: {n,} has no upper limit" {
    const many = "a" ** 1500;
    try expectMatches(&.{
        .{ .pattern = "^a{2,}$", .input = many, .want = true },
        .{ .pattern = "^a{2,}$", .input = "a", .want = false },
        .{ .pattern = "^a{0,}$", .input = "", .want = true },
        .{ .pattern = "^(ab){1,}$", .input = "ababab", .want = true },
        .{ .pattern = "^(ab){1,}$", .input = "", .want = false },
    });
}

test "SONNY-8483: unsupported or malformed patterns do not compile" {
    const patterns = [_][]const u8{
        // Unterminated or out-of-order classes.
        "[abc",    "[",              "[^",          "[a-",       "[\\]",     "[z-a]",
        // Backreferences.
        "(a)\\1",  "[\\1]",          "\\k<n>",
        // Lookaround and named groups.
             "a(?=b)",    "a(?!b)",   "(?<=a)b",
        "(?<!a)b", "(?<n>a)",
        // Property escapes.
               "\\p{L}",      "\\P{L}",    "[\\p{L}]",
        // Escapes without a meaning, or cut short.
        "\\a",
        "\\z",     "\\_\\e",         "[\\B]",       "\\",        "\\x4",     "\\xg0",
        "\\u004",  "\\u{}",          "\\u{110000}", "\\u{41",    "\\c",      "\\c1",
        "\\01",    "\\u{0000000000",
        // Not UTF-8.
        "\xff",
        // Quantifiers without an atom.
               "^a{2}{3}$", "a*{2}",    "a+{2,}",
        "a?{2,3}", "a??{2}",         "{2}",         "^{2}{3}",   "(|{1})",   "a**",
    };
    var accepted: usize = 0;
    for (patterns) |pattern| {
        var re = Regex.compile(pattern, std.testing.allocator) catch |err| {
            try std.testing.expectEqual(error.InvalidPattern, err);
            continue;
        };
        re.deinit(std.testing.allocator);
        std.debug.print("compiled: {f}\n", .{std.zig.fmtString(pattern)});
        accepted += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), accepted);
}

fn compileAndMatch(a: std.mem.Allocator, pattern: []const u8) !void {
    var re = try Regex.compile(pattern, a);
    defer re.deinit(a);
}

test "SONNY-8483: compiling classes is leak-clean under OOM" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        compileAndMatch,
        .{@as([]const u8, "([\\D\\x41-z]{2,}|\\bx\\S){2,3}")},
    );
}

test "SONNY-8483: a brace that starts no quantifier is a literal" {
    const a = std.testing.allocator;
    const cases = [_]struct { pattern: []const u8, input: []const u8 }{
        .{ .pattern = "^(?:{[a-z]+})$", .input = "{abc}" },
        .{ .pattern = "^(?:{})$", .input = "{}" },
        .{ .pattern = "^(?:{,2})$", .input = "{,2}" },
        .{ .pattern = "^(?:{2)$", .input = "{2" },
        .{ .pattern = "^(?:{2,x})$", .input = "{2,x}" },
        .{ .pattern = "^(?:a{2}){3}$", .input = "aaaaaa" },
    };
    for (cases) |case| {
        errdefer std.debug.print("pattern: {s}\n", .{case.pattern});
        var re = try Regex.compile(case.pattern, a);
        defer re.deinit(a);
        try std.testing.expect(try re.match(case.input, 1000));
    }
}

test "SONNY-8483: many alternatives compile in linear time and match" {
    const a = std.testing.allocator;
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(a);
    try pattern.appendSlice(a, "^(?:");
    try pattern.appendNTimes(a, '|', 30_000);
    try pattern.appendSlice(a, "xyz)$");
    // Copying the program for each alternative would take gigabytes.
    var counting = std.testing.FailingAllocator.init(a, .{});
    var re = try Regex.compile(pattern.items, counting.allocator());
    defer re.deinit(a);
    try std.testing.expect(counting.allocated_bytes < 64 * 1024 * 1024);
    try std.testing.expect(try re.match("xyz", 1_000_000));
    try std.testing.expect(!try re.match("xy", 1_000_000));
}

test "SONNY-8483: repeating a class does not copy it" {
    const a = std.testing.allocator;
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(a);
    // Every second code point, in descending order, so no two ranges join.
    try pattern.append(a, '[');
    var cp: u21 = 0x9000;
    while (cp > 0x4000) : (cp -= 2) {
        var buf: [4]u8 = undefined;
        try pattern.appendSlice(a, buf[0..try unicode.encodeUtf8(cp, &buf)]);
    }
    try pattern.appendSlice(a, "]{2}");
    {
        var re = try Regex.compile(pattern.items, a);
        defer re.deinit(a);
        try std.testing.expect(try re.match("\u{4002}\u{9000}", 1_000_000));
        try std.testing.expect(!try re.match("\u{4002}\u{4003}", 1_000_000));
    }
    pattern.items.len -= "{2}".len;
    try pattern.appendSlice(a, "{1000}");

    // One class of 80 kB; a copy per repetition would take 80 MB.
    const buffer = try a.alloc(u8, 8 * 1024 * 1024);
    defer a.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    var re = try Regex.compile(pattern.items, fixed.allocator());
    defer re.deinit(fixed.allocator());
    try std.testing.expect(!try re.match("aaa", 1_000_000));
}

test "SONNY-8483: discarded repetitions count towards the compile budget" {
    const a = std.testing.allocator;
    const pattern = "((a{1000}){90}){0}" ** 100;
    try std.testing.expectError(error.InvalidPattern, Regex.compile(pattern, a));
}

test "SONNY-8483: a bounded repetition takes time linear in the string" {
    const a = std.testing.allocator;
    const x = "x" ** 1001;
    const cases = [_]struct { pattern: []const u8, input: []const u8, matches: bool }{
        .{ .pattern = "^.{0,1000}$", .input = x[0..300], .matches = true },
        .{ .pattern = "^.{0,1000}$", .input = x[0..1000], .matches = true },
        .{ .pattern = "^.{0,1000}$", .input = x, .matches = false },
        .{ .pattern = "^[a-z]{1,1000}$", .input = x[0..1000], .matches = true },
        .{ .pattern = "^[a-z]{1,1000}$", .input = x, .matches = false },
        .{ .pattern = "^(a{0,3}b){0,50}$", .input = "aaab" ** 50, .matches = true },
        .{ .pattern = "^(a{0,3}b){0,50}$", .input = "aaab" ** 51, .matches = false },
        .{ .pattern = "^(a{0,3}b){0,50}$", .input = "aaaab" ** 10, .matches = false },
        .{ .pattern = "^((a{0,3}b){0,5}c){2,10}$", .input = "aaabbcc" ** 5, .matches = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("pattern: {s}\n", .{case.pattern});
        var re = try Regex.compile(case.pattern, a);
        defer re.deinit(a);
        try std.testing.expectEqual(case.matches, try re.match(case.input, 20_000));
    }
}

/// A pattern as a tree, matched by the definition of its operators.
const ReferencePattern = union(enum) {
    char: u8,
    any,
    empty,
    concat: [2]*const ReferencePattern,
    either: [2]*const ReferencePattern,
    repeat: struct { sub: *const ReferencePattern, min: u8, max: ?u8 },

    fn random(r: std.Random, arena: std.mem.Allocator, depth: usize) !*const ReferencePattern {
        const node = try arena.create(ReferencePattern);
        node.* = if (depth == 0) switch (r.uintLessThan(u8, 8)) {
            0 => .any,
            1 => .empty,
            else => |n| .{ .char = 'a' + n % 2 },
        } else switch (r.uintLessThan(u8, 5)) {
            0, 1 => .{ .concat = .{ try random(r, arena, depth - 1), try random(r, arena, depth - 1) } },
            2 => .{ .either = .{ try random(r, arena, depth - 1), try random(r, arena, depth - 1) } },
            else => blk: {
                const min = r.uintLessThan(u8, 3);
                break :blk .{ .repeat = .{
                    .sub = try random(r, arena, depth - 1),
                    .min = min,
                    .max = if (r.uintLessThan(u8, 4) == 0) null else min + r.uintLessThan(u8, 4),
                } };
            },
        };
        return node;
    }

    fn write(self: ReferencePattern, w: *std.Io.Writer) !void {
        switch (self) {
            .char => |c| try w.writeByte(c),
            .any => try w.writeByte('.'),
            .empty => try w.writeAll("()"),
            .concat => |subs| for (subs) |sub| try sub.write(w),
            .either => |subs| {
                try w.writeByte('(');
                try subs[0].write(w);
                try w.writeByte('|');
                try subs[1].write(w);
                try w.writeByte(')');
            },
            .repeat => |r| {
                try w.writeByte('(');
                try r.sub.write(w);
                if (r.max) |max| try w.print("){{{d},{d}}}", .{ r.min, max }) else try w.print("){{{d},}}", .{r.min});
            },
        }
    }

    /// Where matches that start at one of the positions `starts` can end, as
    /// sets of positions.
    fn ends(self: ReferencePattern, input: []const u8, starts: u32) u32 {
        switch (self) {
            .empty => return starts,
            .char, .any => {
                var result: u32 = 0;
                for (input, 0..) |c, i| {
                    const at = @as(u32, 1) << @intCast(i);
                    if (starts & at != 0 and (self == .any or c == self.char)) result |= at << 1;
                }
                return result;
            },
            .concat => |subs| return subs[1].ends(input, subs[0].ends(input, starts)),
            .either => |subs| return subs[0].ends(input, starts) | subs[1].ends(input, starts),
            .repeat => |r| {
                var last = starts;
                for (0..r.min) |_| last = r.sub.ends(input, last);
                var result = last;
                // Without an upper bound, nothing new comes after one round
                // for each position.
                for (0..r.max orelse r.min + input.len + 1) |i| {
                    if (i < r.min) continue;
                    last = r.sub.ends(input, last);
                    result |= last;
                }
                return result;
            },
        }
    }
};

test "SONNY-8483: random patterns match like the definition of their operators" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(8483);
    for (0..1500) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const reference = try ReferencePattern.random(prng.random(), arena, 4);
        var source: std.Io.Writer.Allocating = .init(arena);
        try reference.write(&source.writer);
        const anchored = try std.fmt.allocPrint(arena, "^({s})$", .{source.written()});
        const whole = try Regex.compile(anchored, arena);
        const part = try Regex.compile(source.written(), arena);
        // Every string of up to six letters "a" and "b"
        for (1..1 << 7) |bits| {
            const len = std.math.log2_int(usize, bits);
            var buf: [6]u8 = undefined;
            for (buf[0..len], 0..) |*c, i| c.* = if (bits >> @intCast(i) & 1 == 0) 'a' else 'b';
            const input = buf[0..len];
            errdefer std.debug.print("pattern: {s}, input: {s}\n", .{ source.written(), input });
            const all = @as(u32, 1) << @intCast(len);
            try std.testing.expectEqual(reference.ends(input, 1) & all != 0, try whole.match(input, 1_000_000));
            try std.testing.expectEqual(reference.ends(input, 2 * all - 1) != 0, try part.match(input, 1_000_000));
        }
    }
}

test "SONNY-8483: a match does not depend on the matches before it" {
    const a = std.testing.allocator;
    const patterns = [_][]const u8{ "^a*b$", "(a|b){2,4}c", "", "^(a?b?){0,3}$", "a{5}|b" };
    const inputs = [_][]const u8{ "", "aab", "babc", "aaaaa", "ababab", "ababcab" };
    var scratch: Scratch = .{ .a = a };
    defer scratch.deinit();
    for (0..6) |old| {
        for (patterns) |pattern| {
            var re = try Regex.compile(pattern, a);
            defer re.deinit(a);
            for (inputs) |input| {
                errdefer std.debug.print("pattern: {s}, input: {s}\n", .{ pattern, input });
                if (old > 0) {
                    // The generations start again, and all marks are from one
                    // of the first.
                    @memset(scratch.marks.items, @intCast(old));
                    scratch.generation = std.math.maxInt(u32);
                }
                var budget: Budget = .{ .remaining = 1000 };
                const expected = try re.match(input, 1000);
                try std.testing.expectEqual(expected, try re.matchWithin(input, &budget, &scratch));
            }
        }
    }
}

test "SONNY-8483: class members are found by binary search" {
    var prng = std.Random.DefaultPrng.init(8483);
    const r = prng.random();
    for (0..200) |_| {
        var buf: [12]Range = undefined;
        const ranges = buf[0..r.uintAtMost(usize, buf.len)];
        for (ranges) |*range| {
            const lo = r.uintLessThan(u21, 60);
            range.* = .{ lo, lo + r.uintLessThan(u21, 5) };
        }
        var expected: [70]bool = @splat(false);
        for (ranges) |range| @memset(expected[range[0] .. range[1] + 1], true);
        const normalized = normalizeRanges(ranges);
        for (expected, 0..) |member, c| {
            try std.testing.expectEqual(member, matchCharClass(@intCast(c), normalized));
        }
    }
}
