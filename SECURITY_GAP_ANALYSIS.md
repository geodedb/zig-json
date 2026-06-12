# Security Gap Analysis — Zig JSON Library

Adversarial defensive review focused on **untrusted input** reaching the parser,
tokenizer, number model, regex engine, schema validator, CBOR decoder, JSONPath
engine, and time parser. Every finding cites `file:line` with the vulnerable
code. Threat model: an attacker fully controls the JSON / CBOR / pattern / schema
/ timestamp bytes handed to the public API.

Build-mode note: Zig integer overflow, negative-to-unsigned `@intCast`, and
unsigned subtraction underflow are **safety-checked panics** in `Debug` and
`ReleaseSafe` (the modes most security-conscious deployments ship). In
`ReleaseFast`/`ReleaseSmall` the same sites are undefined behavior. Either way a
remote attacker controls the trigger, so they are treated as reachable DoS /
memory-safety defects.

## Summary

| ID | Severity | Category | File:Line | One-line |
|----|----------|----------|-----------|----------|
| SEC-0001 | High | dos / memory-safety | src/cbor.zig:728 | CBOR tag nesting bypasses depth limit → unbounded native recursion → stack overflow |
| SEC-0002 | High | dos | src/tokenizer.zig:501 | Streaming `readValue`/`readObject`/`readArray` recurse with no depth bound; `max_depth` never enforced |
| SEC-0003 | High | dos | src/number.zig:186 | `isMultipleOf` zero-pads by attacker-controlled exponent diff → multi-GB allocation (reachable via schema `multipleOf`) |
| SEC-0004 | High | dos | src/number.zig:58 | Exponent accumulation overflows `i32` → panic on `json.parse("1e9999999999")` |
| SEC-0005 | High | dos | src/regex_ecma262.zig:248 | `{n}` / `{n,m}` quantifier expands to `n` instructions with no cap → compile-time OOM (schema `pattern`) |
| SEC-0006 | Medium | dos | src/cbor.zig:636 | CBOR array/map allocated eagerly from unvalidated length field (no length-vs-remaining check; 32-bit `@intCast` panic) |
| SEC-0007 | Medium | dos | src/time.zig:480 | `daysToDate` year-by-year loop + `i32` year overflow / negative-year `@intCast` panic from untrusted Unix-seconds number |
| SEC-0008 | Medium | dos | src/regex_ecma262.zig:285 | Regex tries every start position, each with a fresh `max_steps` budget → O(n·max_steps) work per match |
| SEC-0009 | Medium | dos / memory-leak | src/cbor.zig:639 | Definite array/map decode leaks already-decoded children on malformed trailing input |
| SEC-0010 | Medium | dos | src/number.zig:200 | `bigIntMod`/`stringToU64` unchecked `u64` overflow → panic / wrong validation on large `multipleOf` divisor |
| SEC-0011 | Low | dos | src/jsonpath.zig:366 | `executeQuery`/`recursiveDescend` recurse to instance depth with no bound (public API over arbitrary `Value`) |
| SEC-0012 | Low | dos | src/number.zig:83 | Leading-zero strip uses `orderedRemove(0)` in a loop → O(n²) on crafted lexeme |
| SEC-0013 | Low | input-validation | src/tokenizer.zig:1198 | Reader tokenizer appends UTF-8 continuation bytes without validating them |
| SEC-0014 | Low | correctness / validation-bypass | src/tokenizer.zig:589 | `parseNumberToken` drops fractional digits → wrong `Number`, skews schema numeric comparisons |
| SEC-0015 | Info | ssrf | src/json.zig:373 | External `$ref` resolver callback enables SSRF if integrator fetches arbitrary URIs |
| SEC-0016 | Medium | correctness / dos | src/parallel.zig:102 | `parallelProcessLines`/`parallelArrayProcess`/`parallelSum` chunking drops the input tail; tally then reads never-written `results` (unvalidated lines + uninitialized `bool` load) |
| SEC-0017 | Medium | dos | src/jsonpath.zig:445 | JSONPath slice `i += step` overflows `i64` on `$[1::9223372036854775807]` → panic (distinct from the known `step<=0` / minInt-index items) |
| SEC-0018 | Medium | dos | src/jsonld.zig:686 | `processContext` recurses on nested `@context` arrays (and loader strings) with no depth bound → stack overflow (not covered by the JSON-LD recursion items in QUALITY) |
| SEC-0019 | Medium | dos / memory-leak | src/jsonld.zig:956 | `generateNodeMap` deep-clones each ancestor subtree (O(n²) memory) and leaks the prior node on duplicate `@id` overwrite |
| SEC-0020 | Low | injection / output-encoding | src/emitter.zig:259 | U+2028/U+2029 emitted raw by default (JS string-literal breakout when JSON is embedded in `<script>`/JSONP); escape path uses non-validating `decodeUtf8` |
| SEC-0021 | Medium | dos | src/emitter.zig:329 | `emitValue` / `encode.encodeJsonValue` / `unmarshal.cloneValue` / `freeClonedValue` serialization+clone tree-walkers recurse with no depth bound over attacker `Value` |
| SEC-0022 | High | memory-safety / use-after-free | src/tokenizer.zig:622 | Reader-path `Number.lexeme` aliases the reused/freed `number_buffer` (cycle-1 owned `digits` but not `lexeme`) → dangling pointer; serializing a `readValueFromReader` value is a UAF |
| SEC-0023 | Medium | dos / validation-bypass | src/number.zig:217 | New `isMultipleOf` fast/slow paths assume digit-only `digits`; CBOR `NaN`/`Infinity`/float `digits` (`.`/`e`) make `(c - '0')` underflow → panic / wrong modulus via schema `multipleOf` |
| SEC-0024 | Low | dos | src/tokenizer.zig:1108 | Reader-stream `Token.offset`/`line`/`col` are `u32`; `@intCast(total_read)` / `+= 1` overflow → panic on >4 GiB attacker streams (newly reachable via SEC-0002 streaming) |
| SEC-0025 | High | dos / resource-exhaustion | src/regex_ecma262.zig:287 | **Net-new (cycle-1 regex rewrite).** Nested bounded quantifiers multiply at compile time: `applyBounded` clones the whole inner fragment `n` times, and the new group support lets `((a{1000}){1000}){1000}` expand to ~10⁹ instructions (~40 GB). `max_repeat=1000` caps each `{n}` individually but there is no total-instruction ceiling → OOM at `Regex.compile` of a ~25-byte schema `pattern`. |
| SEC-0026 | Medium | dos | src/emitter.zig:178 | **Net-new (incomplete SEC-0021 fix).** Streaming `emitter.Encoder.writeValue` (public via `json.streamingEncoder`) recurses on `.arr`/`.obj` with no depth bound; SEC-0021 added `max_serialize_depth` only to the buffered `emitValue`/`encodeJsonValue` walkers, missing this sibling. A deep attacker/hand-built `Value` overflows the native stack. |
| SEC-0027 | Medium | dos / resource-exhaustion | src/regex_ecma262.zig:145 | **Net-new (cycle-1 regex rewrite).** The recursive-descent regex compiler (`parseAlternation`→`parseConcat`→`parseAtom`→`parseAlternation` for groups) has no recursion-depth bound; a deeply nested-group `pattern` (`(((…)))`) overflows the native stack at compile time. Groups were inert no-ops at base 284b139, so this recursion path is new. |
| SEC-0028 | Low | validation-bypass | src/schema.zig:1070 | **Pre-existing; contradicts the cycle-1 fail-closed `$ref` claim.** `validateNode`'s `max_ref_depth` cap is a bare `return;` with no `addError`, so a `$ref` chain exceeding the cap drops all deeper constraints and the subtree validates with zero errors (fail-OPEN). The cycle-1 QUAL-0009 fix made the *unresolved*-`$ref` branch fail closed but left the *depth-exhausted* branch fail open. |

---

## SEC-0001: CBOR tag nesting bypasses the nesting-depth limit → stack overflow

- **Severity:** High
- **File:** src/cbor.zig:728 (also streaming variant src/cbor.zig:1409)
- **Category:** dos / memory-safety
- **Status:** Closed (cycle 1)
- **Resolution:** `decodeTagged` (one-shot and streaming) now increments `self.depth` (with `defer self.depth -= 1`) before recursing into `decodeValue`, so the existing `max_depth` guard fires and a long run of `0xC0` tag bytes returns `error.NestingTooDeep` instead of overflowing the stack. Regression tests cover both decoder paths.
- **Evidence:**

```zig
fn decodeValue(self: *Self) CborError!json.Value {
    if (self.depth > self.options.max_depth) {     // depth checked here
        return error.NestingTooDeep;
    }
    ...
    .tagged => self.decodeTagged(additional),
}
fn decodeTagged(self: *Self, additional: u5) !json.Value {
    const tag = try self.readArgument(additional);
    if (tag == @intFromEnum(Tag.self_describe)) {
        return self.decodeValue();                 // recurse, depth NOT incremented
    }
    const value = try self.decodeValue();          // recurse, depth NOT incremented
    return value;
}
```

`decodeArray`/`decodeMap` increment `self.depth`, but `decodeTagged` does not.
A CBOR major-type-6 byte (`0xC0`..`0xDB`) recurses straight back into
`decodeValue` while `depth` stays constant, so the `max_depth` guard never fires.

- **Why exploitable:** A tiny input consisting of N tag bytes followed by any
  value — e.g. `0xC0 0xC0 0xC0 … 0xC0 0x00` — drives N levels of native
  recursion. `json.cborDecode` of ~100 KB of `0xC0` overflows the call stack and
  crashes the process (SIGSEGV). No allocation cap, no depth cap. `cborToDiagnostic`
  and the streaming decoder share the same flaw.
- **Remediation:** Increment `self.depth` (with `defer self.depth -= 1`) in
  `decodeTagged` exactly as in `decodeArray`/`decodeMap`, or convert tag handling
  to an explicit loop that counts each tag against `max_depth`.
- **Acceptance criteria:** Add a test that decodes `[_]u8{0xC0} ** 100000 ++ [_]u8{0x00}`
  and asserts `error.NestingTooDeep` (not a crash). Fails (stack overflow) before, passes after.

## SEC-0002: Streaming tokenizer `readValue` recursion is unbounded; `max_depth` is never enforced

- **Severity:** High
- **File:** src/tokenizer.zig:501 (`readValue`/`readArray`/`readObject`), src/tokenizer.zig:1394 (`readValueFromReader`/`readArrayFromReader`/`readObjectFromReader`), src/tokenizer.zig:174 (`skipValue`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** A `depth` counter is now threaded through both value-reader
  paths (`readValueDepth`→`readArray`/`readObject` and
  `readValueFromReaderDepth`→`readArrayFromReader`/`readObjectFromReader`) and is
  checked against `opts.max_depth` (default 256) on entry to every container,
  returning `error.MaxDepthExceeded` instead of recursing into a stack overflow.
  The public `readValue`/`readValueFromReader` signatures are unchanged (they
  delegate to the depth-tracking internals starting at depth 0). Both `skipValue`
  paths were rewritten to a single fully **iterative** scan with a `usize` depth
  bounded by `max_depth`, eliminating both the old `u16` counter overflow (panic
  at >65535) and the `skipArrayContents` native recursion. Partial containers are
  freed on the depth error via `errdefer`, so the limit path is leak-clean under
  `std.testing.allocator`. Tests: "readValue enforces max_depth on deep nesting
  (SEC-0002)" and "readValueFromReader enforces max_depth (SEC-0002)" feed 5000
  `[` bytes and assert `error.MaxDepthExceeded`.
- **Evidence (original):**

```zig
pub fn readValue(tokenizer: *Tokenizer) TokenizerError!json.Value {
    const token = try tokenizer.next();
    return switch (token.type) {
        ...
        .array_start => try readArray(tokenizer),   // -> readValue -> readArray ...
        .object_start => try readObject(tokenizer),  // unbounded native recursion
        ...
    };
}
```

`TokenizerOptions.max_depth` (src/tokenizer.zig:66) is declared but **never read**
anywhere (`grep max_depth src/tokenizer.zig` → only the two struct defaults).
`readArray`/`readObject`/`readValueFromReader` recurse without any depth counter.

- **Why exploitable:** `json.readValue` / `json.readValueFromReader` on input like
  `"[[[[[…"` (N open brackets) recurses N frames deep → stack-overflow crash. The
  reader-based variant is worse: it reads from a socket/file, so an attacker can
  stream `[` bytes indefinitely and crash the consumer without ever sending a
  complete document. `skipValue` (line 174) additionally increments `depth: u16`
  with `depth += 1` and recurses via `skipArrayContents`, so it both overflows the
  `u16` at >65535 nesting (panic) and overflows the native stack for alternating
  array/object nesting.
- **Remediation:** Thread a `depth` argument through `readValue`/`readArray`/
  `readObject` (and the reader variants and `skipValue`), checking it against
  `opts.max_depth` and returning an error when exceeded.
- **Acceptance criteria:** Test that `json.readValue` on `"[" ** 100000` returns an
  error instead of crashing; test that `skipValue` on `"{" ** 70000` returns an
  error instead of panicking.

## SEC-0003: `isMultipleOf` zero-pads by attacker-controlled exponent difference → multi-GB allocation

- **Severity:** High
- **File:** src/number.zig:186 (reached from src/schema.zig:1146)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** `isMultipleOf` no longer materializes the zero-padded digit
  string. The `10^exp_diff` factor is folded in via modular exponentiation
  (`powMod`, O(log exp_diff)); the per-call `page_allocator` byte-by-byte append
  loop is gone. Instance `1e2000000000` against `multipleOf:1`/`5`/`3`/`7` now
  completes in O(1) memory (regression tests `isMultipleOf - huge exponent
  difference is bounded`; suite MaxRSS ~9M).
- **Evidence:**

```zig
const exp_diff = n_exp - d_exp;
var n_int: std.ArrayList(u8) = .empty;
defer n_int.deinit(std.heap.page_allocator);
n_int.appendSlice(std.heap.page_allocator, n.digits) catch return false;
for (0..@intCast(exp_diff)) |_| {                       // exp_diff up to ~2.1e9
    n_int.append(std.heap.page_allocator, '0') catch return false;
}
```

`n_exp` / `d_exp` are the `i32 exp10` fields of the instance number and the schema
`multipleOf` number. Both are attacker-influenced: a JSON number like
`1e2000000000` parses to `exp10 = 2_000_000_000` (fits in `i32`), and a schema
`{"multipleOf": 1e-1000000000}` yields `d_exp = -1_000_000_000`.

- **Why exploitable:** Schema validation at src/schema.zig:1146 calls
  `number_mod.isMultipleOf(num, mult)` with `num` = untrusted instance. With any
  `multipleOf` present, an instance value of `1e2000000000` makes `exp_diff ≈ 2e9`,
  so the loop appends ~2 billion `'0'` bytes one at a time through
  `page_allocator` → multi-gigabyte allocation + huge CPU before the inevitable
  OOM. Trivial remote DoS against any service validating numbers with `multipleOf`.
- **Remediation:** Reject / short-circuit when `exp_diff` exceeds a sane bound
  (e.g. a few thousand) and treat such magnitudes via the exponent arithmetic
  instead of materializing the digit string; never use `page_allocator` for
  input-sized work — accept an allocator argument.
- **Acceptance criteria:** Validate `{"type":"integer","multipleOf":1}` against
  instance `1e2000000000` and assert it completes in O(1) memory without OOM.

## SEC-0004: Exponent accumulation overflows `i32` → panic on default parse path

- **Severity:** High
- **File:** src/number.zig:58 (also src/tokenizer.zig:577 `parseNumberToken`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** Exponent accumulation in `parseNumber` now uses saturating
  arithmetic (`*|`, `+|`, saturating negation `0 -| exp_val`), and the
  fractional-digit adjustment uses a checked cast + saturating subtract
  (`exp10 -|= frac_i32`). `1e9999999999` clamps `exp10` to `maxInt(i32)` and
  `1e-9999999999` to `-maxInt(i32)` — both defined finite sentinels, no panic.
  The streaming tokenizer twin at tokenizer.zig (`parseNumberToken`) is **now
  also closed** (cycle 1, tokenizer task): it accumulates the exponent with the
  same saturating ops (`*|`/`+|`, saturating negation) and a checked
  fractional-digit subtract (`exp10 -|= frac_i32`). Tests "readValue absurd
  exponent does not panic" and "readValueFromReader absurd exponent does not
  panic" cover `1e9999999999`, `1e-9999999999`, `2.5e9999999999` via the streaming
  path. Regression tests `parse number - absurdly large exponent does not panic`
  (+ negative + leading-zero-run variants) cover the number.zig path.
- **Evidence:**

```zig
var exp_val: i32 = 0;
while (pos < lexeme.len and lexeme[pos] >= '0' and lexeme[pos] <= '9') {
    exp_val = exp_val * 10 + @as(i32, lexeme[pos] - '0');   // overflows i32
    pos += 1;
}
```

The strict parser places no limit on the number of exponent digits
(`parseExponent`, src/parser.zig:635, loops over all digits), so the lexeme passed
to `number_mod.parseNumber` can have an arbitrarily large exponent.

- **Why exploitable:** `json.parse(a, "1e9999999999", .{}, &err)` — a 12-byte
  document on the **default** code path — drives `exp_val` past `2^31-1`, panicking
  the process in `Debug`/`ReleaseSafe` (UB in `ReleaseFast`). The streaming
  tokenizer's `parseNumberToken` (src/tokenizer.zig:577) has the identical bug and
  is reachable via `json.readValue`.
- **Why exploitable (secondary):** src/number.zig:65 `exp10 -= @intCast(frac_digits)`
  panics if `frac_digits > 2^31` (multi-GB fractional part), and `exp10` can
  itself overflow on subtraction.
- **Remediation:** Parse the exponent with overflow-checked arithmetic
  (`std.math.add`/`mul` or saturating ops) and clamp absurd magnitudes to a
  sentinel that the rest of the number model already handles; bound the accepted
  exponent-digit count.
- **Acceptance criteria:** `json.parse` of `"1e9999999999"` and `"1e-9999999999"`
  returns `error.JsonParse`/`InvalidNumber` (or a clamped value), never panics.

## SEC-0005: Regex bounded-repetition `{n}` / `{n,m}` expands without a cap → compile-time OOM

- **Severity:** High
- **File:** src/regex_ecma262.zig:248 (parse of `{`, lines 210–262)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** Bounded-repetition parsing (`Parser.applyBounded` in `src/regex_ecma262.zig`) now enforces a hard `max_repeat = 1000` ceiling on both `n` and `m`. Digit accumulation uses overflow-checked `std.math.mul`/`add` (no `usize` panic on long digit runs), and any `n` or `m` exceeding the cap returns `error.InvalidPattern` **before** any instruction is appended. The cap value matches the pre-existing implicit `{n,}` ceiling, so previously-accepted patterns are unchanged. Because `src/schema.zig:401,457` compile patterns with `try`, an over-cap schema `pattern` now surfaces as a defined compile error instead of an allocation attempt. (A latent leak in `Regex.compile` — the duped pattern string leaked on any compile error — was also fixed with an `errdefer`.) Verified: `Regex.compile("a{1000000000}")` and `Regex.compile("a{0,1000000000}")` return `error.InvalidPattern` in O(1) memory, while `a{5}` and `a{2,4}` still compile and match. Regression tests `regex bounded repetition exact cap (SEC-0005)`, `regex bounded repetition exact still works (SEC-0005)`, `regex bounded repetition range still works (SEC-0005)` added co-located.
- **Evidence:**

```zig
while (i < pattern.len and pattern[i] >= '0' and pattern[i] <= '9') {
    min = min * 10 + (pattern[i] - '0');   // no upper bound
    i += 1;
}
...
for (0..min) |_| { try instructions.append(a, last_inst); }      // n copies
const optional_count = max -| min;
for (0..optional_count) |_| {                                    // (max-min) split+copy
    ...
    try instructions.append(a, .{ .op = .split, ... });
    try instructions.append(a, last_inst);
}
```

`min`/`max` are parsed from the pattern with no ceiling; the instruction list grows
linearly in `n`.

- **Why exploitable:** A schema `pattern` of `"a{1000000000}"` (or `"a{0,1000000000}"`)
  forces the compiler to append ~10⁹ `Instruction` structs (~40 bytes each →
  ~40 GB) → OOM/DoS at schema-compile time. `{n,}` is capped at 1000
  (src/regex_ecma262.zig:233) but `{n}` and `{n,m}` are not. `min * 10` can also
  overflow `usize` (panic) for very long digit runs. Applies wherever a
  pattern/schema is attacker-supplied (validation-as-a-service, user-defined rules).
- **Remediation:** Cap `min`/`max` to a small constant (e.g. 1000, like the open-
  ended case) and reject larger repetitions with `error.InvalidPattern`; use
  overflow-checked accumulation.
- **Acceptance criteria:** `Regex.compile("a{1000000000}", a)` returns
  `error.InvalidPattern` instead of attempting a giant allocation.

## SEC-0006: CBOR array/map allocated eagerly from an unvalidated length field

- **Severity:** Medium
- **File:** src/cbor.zig:636 (`decodeArray`), src/cbor.zig:683 (`decodeMap`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** Definite-length array/map decode now rejects a declared length greater than the bytes remaining (`if (length > self.data.len - self.pos) return error.UnexpectedEof;`) before allocating, and builds the container incrementally via `ArrayList` (capacity bounded by remaining input). A 5-byte header claiming ~2.1e9 elements now returns `error.UnexpectedEof` in O(1) memory (verified: MaxRSS 7M, no `OutOfMemory`).
- **Evidence:**

```zig
const length = try self.readArgument(additional);   // up to 2^64-2, attacker-set
...
const items = try self.allocator.alloc(json.Value, @intCast(length));
errdefer self.allocator.free(items);
for (items) |*item| { item.* = try self.decodeValue(); }
```

There is no check that `length` is consistent with the number of bytes actually
remaining in `self.data`. A definite-length array/map of N elements needs at
least N bytes of payload, but the allocation precedes any payload read.

- **Why exploitable:** A 5–9 byte header such as `0x9A 0x7F 0xFF 0xFF 0xFF`
  (array length ≈ 2.1 billion) requests `alloc(json.Value, 2.1e9)` ≈ 120 GB. On
  allocators/systems without overcommit this is an immediate OOM-kill vector; on
  32-bit targets `@intCast(length)` (u64→usize) panics for `length > 2^32`.
  `decodeMap` is identical with `json.Member`.
- **Remediation:** Before allocating, require `length <= (self.data.len - self.pos)`
  (each element consumes ≥1 byte), or grow the container incrementally with
  `ArrayList` like the indefinite-length path already does.
- **Acceptance criteria:** Decoding `&[_]u8{0x9A,0x7F,0xFF,0xFF,0xFF}` returns
  `error.UnexpectedEof`/`error.StringTooLong`-style error in O(1) memory, not a
  multi-GB allocation or panic.

## SEC-0007: `daysToDate` year loop + `i32` year overflow / negative `@intCast` from untrusted timestamp number

- **Severity:** Medium
- **File:** src/time.zig:480 (`daysToDate`), src/time.zig:124 & 164 (`toRfc3339` `@intCast(date.year)`), reached via src/time.zig:178 (`Timestamp.jsonUnmarshal`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** Time conversion is now range-validated and loop-free. A new
  internal `validateUnixSeconds` enforces the supported proleptic-Gregorian
  RFC 3339 range — Unix seconds in `[min_unix_seconds, max_unix_seconds]` =
  `[-62167305600, 253402300799]` (0000-01-01T00:00:00Z .. 9999-12-31T23:59:59Z),
  both exported as `pub const`. `Timestamp.jsonUnmarshal` (the untrusted-number
  entry point) now parses the i64 seconds and calls `validateUnixSeconds`
  **before** constructing the `Timestamp`, returning `error.OutOfRange` for
  absurd values (i64 overflow on parse also maps to `error.OutOfRange`). The
  formatting paths `toRfc3339` and `formatTimestamp` likewise call
  `validateUnixSeconds` up front, so any out-of-range `Timestamp` a caller may
  have built directly via `fromUnix` now yields `error.OutOfRange` instead of a
  negative-to-`u32` `@intCast` panic. `daysToDate` was rewritten from the
  year-by-year loop into Howard Hinnant's O(1) closed-form civil-from-days
  algorithm (no attacker-controlled iteration, no `i32` year overflow); within
  the validated range all intermediates fit in `i64`. Public API is unchanged
  (`fromUnix`, `toRfc3339`, `formatTimestamp` keep their signatures; the latter
  two already returned error unions). Verified: `{"ts": 9223372036854775807}`,
  `{"ts": 999999999999999}`, and a `minInt(i64)` negative value all return
  `error.OutOfRange` with no panic/hang; the year-9999 boundary converts in O(1)
  to `9999-12-31T23:59:59Z`; year-0 and the 2024 epoch round-trips are preserved.
  Co-located regression tests added: `Timestamp jsonUnmarshal rejects huge
  positive Unix seconds (SEC-0007)`, `... rejects huge negative Unix seconds
  (SEC-0007)`, `... accepts in-range values, rejects just outside (SEC-0007)`,
  `... normal epoch round-trip preserved (SEC-0007)`, and `daysToDate
  closed-form matches loop reference across range (SEC-0007)`.
- **Evidence:**

```zig
fn daysToDate(days_since_epoch: i64) DateComponents {
    var year: i32 = 1970;
    if (remaining_days >= 0) {
        while (true) {
            const days_in_year: i64 = if (isLeapYear(year)) 366 else 365;
            if (remaining_days < days_in_year) break;
            remaining_days -= days_in_year;
            year += 1;                 // 1 iteration per year; i32 overflow ~year 2.1e9
        }
    } ...
}
```

```zig
pub fn jsonUnmarshal(allocator: std.mem.Allocator, value: Value) !Timestamp {
    ...
    } else if (value == .num) {
        const secs = std.fmt.parseInt(i64, value.num.lexeme, 10) catch return error.InvalidFormat;
        return Timestamp.fromUnix(secs);     // attacker-controlled seconds
    }
}
```

- **Why exploitable:** Unmarshalling a `Timestamp` from a JSON **number** accepts
  any `i64` seconds. Formatting it (`toRfc3339` / `jsonMarshal` / round-trip /
  logging) calls `daysToDate(secs/86400)`. `{"ts": 9000000000000000000}` makes the
  year loop run ~2.1 billion iterations until `year += 1` overflows `i32` and
  panics (CPU-burn then crash). A large **negative** number makes `date.year < 0`,
  and `toRfc3339` line 140/164 does `@intCast(date.year)` to `u32` → negative-to-
  unsigned panic. Both are remote DoS from a single number field.
- **Remediation:** Compute the year with arithmetic (e.g. days→civil via the
  Howard Hinnant algorithm) instead of an unbounded loop; range-check Unix seconds
  on unmarshal; format years with a signed type.
- **Acceptance criteria:** Unmarshal+marshal of `{"ts": 9223372036854775807}` and
  of a large negative value complete without panic/hang.

## SEC-0008: Regex matches every start position with a fresh step budget → O(n·max_steps)

- **Severity:** Medium
- **File:** src/regex_ecma262.zig:285 (`executeMatch`), reached from src/schema.zig:1171
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** `executeMatch` was rewritten as a single-pass Thompson/Pike NFA simulation. Instead of restarting `runNFA` from every offset (each with its own `max_steps`), it scans the input left-to-right exactly **once**, seeding a fresh start thread at each position so unanchored patterns still match anywhere, while a single shared `Budget` counter bounds total work across all start positions. Every epsilon-closure expansion and per-thread character transition spends one unit; exhausting the budget returns `error.RegexLimit` (which `src/schema.zig` already maps to a non-match via `catch false`). Scratch buffers (`current`/`next`/`in_*`/`work`) are now allocated **once** per `match()` call rather than per start offset. Total work is therefore O(max_steps), independent of input length. The public `match(self, input, max_steps)` signature is unchanged, so `src/schema.zig` keeps compiling. (Allocator note: `match()` has no allocator parameter in the stable API, so the matcher retains `page_allocator` internally but no longer reallocates per start position.) Verified: a 10 KB non-matching input against `^zzzzz$` with a budget of 100 now returns `error.RegexLimit` promptly (a per-start design would silently return `false` after ~n·budget steps), confirming the budget is global; a genuine short match still succeeds. Regression tests `regex global step budget across start positions (SEC-0008)` and `regex global budget allows short matches (SEC-0008)` added co-located.
- **Evidence:**

```zig
fn executeMatch(compiled: *const CompiledRegex, input: []const u8, max_steps: u32) !bool {
    for (0..input.len + 1) |start| {
        if (try runNFA(compiled, input, start, max_steps)) return true;   // fresh budget each start
    }
    return false;
}
```

The `regex_max_steps` limit (default `1_000_000`, src/json.zig:367) is per
`runNFA` call, but `executeMatch` calls `runNFA` once per starting offset.

- **Why exploitable:** Validating a long string (`pattern` keyword; instance up to
  `max_string_len` ≈ 1 MB) against a pattern that fails to match makes the engine
  do up to `(n+1) * max_steps` ≈ 10¹² primitive steps — minutes of CPU per
  request. `runNFA` also discards the caller's allocator and uses `page_allocator`
  (src/regex_ecma262.zig:292,386), reallocating per match.
- **Remediation:** Apply a single global step budget across all start positions
  (decrement one shared counter), or restructure to a Thompson NFA that scans all
  start positions in one left-to-right pass. Honor the caller allocator.
- **Acceptance criteria:** Matching a 100 KB non-matching string against a simple
  pattern stays within a single `max_steps` budget and returns promptly.

## SEC-0009: Definite-length CBOR array/map leaks decoded children on malformed input

- **Severity:** Medium
- **File:** src/cbor.zig:639 (`decodeArray`), src/cbor.zig:686 (`decodeMap`)
- **Category:** dos / memory-leak
- **Status:** Closed (cycle 1)
- **Resolution:** Definite array/map now build into an `ArrayList` whose `errdefer` `freeValue`s every already-decoded child (and the map adds an inner `errdefer` to free a decoded key whose value then fails). Truncated array/map decodes run clean under `std.testing.allocator` (new no-leak regression tests).
- **Evidence:**

```zig
const items = try self.allocator.alloc(json.Value, @intCast(length));
errdefer self.allocator.free(items);          // frees ONLY the outer slice
for (items) |*item| {
    item.* = try self.decodeValue();           // if this fails at i>0, items[0..i] leak
}
```

The `errdefer` releases the `items`/`members` backing array but not the
already-decoded element values (their `lexeme`, `str`, nested `arr`/`obj`
allocations). `decodeMap` additionally leaks `member.k` for decoded pairs.

- **Why exploitable:** An attacker sends an array/map header claiming K elements,
  provides K-1 valid (allocating) elements, then truncates. Every such request
  leaks the heap for the decoded prefix. Repeated requests exhaust memory — a slow
  but reliable DoS against a long-lived decoder.
- **Remediation:** On error, free the already-initialized `items[0..i]` /
  `members[0..i]` (track `i`), or build into an `ArrayList` whose `errdefer`
  frees element contents (as the indefinite-length path does).
- **Acceptance criteria:** Run the truncated-array decode under
  `std.testing.allocator` / a leak-checking allocator and assert no leak.

## SEC-0010: `bigIntMod` / `stringToU64` overflow on large `multipleOf` divisor

- **Severity:** Medium
- **File:** src/number.zig:200 (`bigIntMod`), src/number.zig:205 (`stringToU64`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** `stringToU64` is replaced by `stringToU64Checked` (overflow-safe
  `std.math.mul`/`add`, returns null on overflow). When the divisor fits u64 the
  fast path uses u128 intermediates so `remainder*10` and the power multiply
  cannot overflow; when it exceeds u64, `bigIntMultipleOf` falls back to
  `std.math.big.int` modular reduction (still bounded via modular exponentiation).
  Regression test `isMultipleOf - divisor larger than u64 does not panic`
  (25-digit divisor, correct multiple / non-multiple results).
- **Evidence:**

```zig
fn stringToU64(s: []const u8) u64 {
    var result: u64 = 0;
    for (s) |c| { result = result * 10 + (c - '0'); }   // overflows for >~20 digits
    return result;
}
fn bigIntMod(dividend: []const u8, divisor: []const u8) bool {
    const div_val = stringToU64(divisor);
    var remainder: u64 = 0;
    for (dividend) |d| { remainder = (remainder * 10 + (d - '0')) % div_val; }  // remainder*10 overflows when div_val>~1.8e18
    return remainder == 0;
}
```

- **Why exploitable:** A schema `{"multipleOf": 99999999999999999999}` (or any
  divisor near/over `u64` range) overflows `stringToU64`; even a valid large
  divisor makes `remainder * 10` exceed `u64` in `bigIntMod`. In
  `ReleaseSafe`/`Debug` that is a panic (DoS); in `ReleaseFast` it silently
  computes a wrong modulus, so `multipleOf` validation passes values it should
  reject (validation bypass).
- **Remediation:** Use overflow-checked / wide (`u128`) intermediates, or a proper
  big-integer modulus; reject divisors that don't fit the supported range.
- **Acceptance criteria:** `multipleOf` with a 25-digit divisor validates without
  panic and returns the mathematically correct result.

## SEC-0011: JSONPath query recursion is unbounded over arbitrary `Value` depth

- **Severity:** Low
- **File:** src/jsonpath.zig:366 (`executeQuery`), src/jsonpath.zig:529 (`recursiveDescend`)
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** A `depth: u32` argument is now threaded through both
  `executeQuery` and `recursiveDescend` and checked against the new named
  constant `max_query_depth` (256, mirroring the parser's default `max_depth`),
  returning the new `error.MaxDepthExceeded` once exceeded. Every recursive call
  site passes `depth + 1`. Tests "jsonpath recursive descent depth bound
  (SEC-0011)" (a programmatically-built 100 000-deep array queried with `$..foo`)
  and "jsonpath nested wildcard query depth bound (SEC-0011)" (`$..[*]` over the
  same tree) assert `error.MaxDepthExceeded` instead of a stack-overflow crash.
- **Evidence:**

```zig
fn recursiveDescend(...) PathError!void {
    ...
    if (current == .obj) {
        for (current.obj) |m| {
            try recursiveDescend(arena_alloc, result_alloc, root, m.v, target, parser, results);  // depth = data depth
        }
    } else if (current == .arr) {
        for (current.arr) |item| { try recursiveDescend(...); }
    }
}
```

`json.jsonpath(...)` is public and accepts any `Value`. Recursion depth equals the
instance tree depth with no limit.

- **Why exploitable:** When the `Value` originates from a source that allows deeper
  nesting than the strict parser's 256 (e.g. a hand-built tree, or in principle a
  CBOR-decoded tree under a raised `max_depth`), a `$..x` query stack-overflows.
  Bounded today only because the default parser caps depth at 256.
- **Remediation:** Add an explicit depth counter to `executeQuery`/`recursiveDescend`
  with a configurable limit.
- **Acceptance criteria:** A query against a programmatically built 1e6-deep array
  returns an error rather than crashing.

## SEC-0012: Leading-zero normalization is O(n²) via `orderedRemove(0)`

- **Severity:** Low
- **File:** src/number.zig:83
- **Category:** dos
- **Status:** Closed (cycle 1)
- **Resolution:** The `orderedRemove(0)`-in-a-loop is gone. Leading zeros are
  skipped by advancing a `start` index and trailing zeros by retreating an `end`
  index, then the normalized slice `digits_buf.items[start..end]` is duped once —
  O(n) total. Regression tests `parse number - thousands of leading zeros
  normalize correctly` and `... all zeros normalizes to zero`.
- **Evidence:**

```zig
while (digits_buf.items.len > 1 and digits_buf.items[0] == '0') {
    _ = digits_buf.orderedRemove(0);   // O(n) shift each iteration → O(n²)
}
```

- **Why exploitable:** `orderedRemove(0)` shifts the whole buffer on every leading
  zero. The strict parser rejects leading zeros, but `number_mod.parseNumber` is
  exported (`json.number_mod`) and callable on arbitrary lexemes; a lexeme of
  `"0"*1_000_000 ++ "1"` costs ~10¹² byte moves.
- **Remediation:** Compute the count of leading zeros once and slice
  (`digits_buf.items[k..]`) instead of removing one at a time.
- **Acceptance criteria:** `parseNumber` of a 1 MB leading-zero lexeme completes in
  linear time.

## SEC-0013: Reader tokenizer appends UTF-8 continuation bytes without validating them

- **Severity:** Low
- **File:** src/tokenizer.zig:1198
- **Category:** input-validation
- **Status:** Closed (cycle 1)
- **Resolution:** The reader-based `scanString` UTF-8 branch now assembles the
  full multi-byte sequence into a fixed `[4]u8` buffer and validates it with
  `unicode.isValidUtf8Seq` (which rejects bad continuation bytes, overlong forms,
  and surrogate encodings) **before** appending — mirroring the in-memory
  tokenizer. Invalid sequences return `error.InvalidUtf8`. Test
  "ReaderTokenizer rejects invalid UTF-8 in strings (SEC-0013)" feeds the
  UTF-8-encoded surrogate `"\xED\xA0\x80"` inside a string and asserts
  `error.InvalidUtf8`.
- **Evidence (original):**

```zig
} else if (c >= 0x80) {
    self.string_buffer.append(self.allocator, c) catch return error.OutOfMemory;
    const seq_len = unicode.utf8SeqLen(c) catch return error.InvalidUtf8;
    var i: usize = 1;
    while (i < seq_len) : (i += 1) {
        const b = self.readByte() catch return error.UnexpectedEof;
        self.string_buffer.append(self.allocator, b) catch return error.OutOfMemory;  // no validation of b
    }
}
```

Unlike the in-memory `Tokenizer.scanString` (src/tokenizer.zig:325, which calls
`unicode.decodeUtf8`), the reader-based path only checks the lead byte's expected
length and copies the continuation bytes verbatim.

- **Why exploitable:** Malformed sequences (bad continuation bytes, overlong forms,
  surrogate encodings) pass through into decoded strings via
  `readValueFromReader`, undermining the library's "strict UTF-8" guarantee and
  potentially smuggling control/overlong bytes to downstream consumers.
- **Remediation:** Validate the assembled sequence with
  `unicode.isValidUtf8Seq` / `decodeUtf8` before appending, mirroring the
  in-memory tokenizer.
- **Acceptance criteria:** Reader tokenizing `"\xED\xA0\x80"` (UTF-8 surrogate)
  inside a string returns `error.InvalidUtf8`.

## SEC-0014: `parseNumberToken` drops fractional digits → wrong `Number`

- **Severity:** Low
- **File:** src/tokenizer.zig:589
- **Category:** correctness / validation-bypass
- **Status:** Closed (cycle 1)
- **Resolution:** `parseNumberToken` now builds `Number.digits` from the full
  mantissa (integer ++ fraction without the decimal point) with leading/trailing
  zero normalization matching `number.zig:parseNumber`, so the streaming value
  equals the canonical parser's value. The function takes an allocator and
  returns an owned `digits` buffer; `freeValue` now frees `.num.digits`, and the
  reader path dupes the digits (the reused number buffer no longer aliases across
  numbers). Tests "readValue fractional numbers match canonical parser
  (SEC-0014/GAP-0001)" and its reader variant assert
  `number_mod.compare == 0` against `json.parse` for `3.14`, `0.5`, `123.456`,
  `1e3`, `2.5e-2`, `-0.001`, `42`. (See GAP-0001 for the full account.)
- **Evidence (original):**

```zig
// Build digits string (integer + fraction without decimal point)
const digits = if (frac_end > frac_start)
    lexeme[start..int_end] // We'll need to concatenate, but for now just use integer part
else
    lexeme[start..int_end];
```

Both branches return only the integer part; the comment confirms the fraction is
discarded. `"3.14"` becomes `digits = "3"`, `exp10 = -2` → value `0.03`.

- **Why exploitable:** Any `Number` produced by the streaming tokenizer
  (`json.readValue` / `readValueFromReader`) is numerically wrong for fractional
  inputs. If such a value is fed into schema numeric checks (`minimum`, `maximum`,
  `multipleOf`, which compare via `number_mod`), the comparison uses corrupted
  magnitudes — a value-integrity / validation-bypass risk.
- **Remediation:** Build a real digit string (integer ++ fraction without the dot),
  matching `number.zig:parseNumber`.
- **Acceptance criteria:** `readValue` of `3.14` yields a `Number` that
  `number_mod.compare`s equal to the strict parser's `3.14`.

## SEC-0015: External `$ref` resolver enables SSRF (integration hazard)

- **Severity:** Info
- **File:** src/json.zig:373 (`ResolveFn`/`Resolver`), src/schema.zig:130 (`resolveExternalRef`)
- **Category:** ssrf
- **Status:** Closed (cycle 1) — mitigated: no implicit network I/O
- **Resolution:** Confirmed by-design: the library itself performs **no** implicit network or file I/O for `$ref`/`@context` resolution — every fetch is an explicit, caller-supplied callback. On the JSON-LD side (src/jsonld.zig, this task's scope), `RemoteContextLoader.createDocumentLoader` is now documented as an intentional inert no-op that always returns `null`, so obtaining a loader never triggers a fetch; callers must opt in with their own allowlisting `Options.document_loader` or use `preloadContext`. Test "RemoteContextLoader createDocumentLoader is an explicit no-op (GAP-0004/SEC-0015)" asserts the bound loader resolves to `null`. The schema-side `ResolveFn` contract (src/json.zig / src/schema.zig — out of this task's edit scope) remains documented as requiring scheme/host allowlisting in the resolver; no library code fetches on its own.
- **Evidence:**

```zig
pub const ResolveFn = *const fn (ctx: *anyopaque, uri_str: []const u8, a: std.mem.Allocator) anyerror![]const u8;
```

The library hands attacker-controlled `$ref` URI strings from an untrusted schema
to the integrator-supplied resolver.

- **Why exploitable:** The library performs no network I/O itself, but a naive
  resolver that fetches `uri_str` over HTTP turns a malicious schema
  (`{"$ref":"http://169.254.169.254/latest/meta-data/"}`,
  `file:///etc/passwd`, internal hostnames) into an SSRF/file-read primitive.
- **Remediation:** Document that resolvers MUST allowlist schemes/hosts and must
  not follow internal/loopback/link-local targets; consider passing a parsed,
  scheme-validated URI to the callback.
- **Acceptance criteria:** Documentation/contract update plus an example resolver
  that rejects non-allowlisted URIs.

---

### Areas reviewed and found sound

- **`src/parser.zig`** recursive descent is correctly bounded by `depth: u16`
  checked against `max_depth` (default 256) in `checkLimits` before every value,
  array, and object; surrogate-pair handling (lines 451–483) validates high/low
  ranges and rejects lone surrogates; string scanning bounds every multi-byte read
  against `input.len`.
- **`src/unicode.zig`** `decodeUtf8` shift math (`6 * (len - 2 - i)`) stays within
  the `u21` width for all valid lengths; `isValidUtf8Seq` rejects overlongs and
  surrogates.
- **`src/simd.zig`** all vector loops gate on `pos + VECTOR_SIZE <= input.len` and
  fall back to scalar for the tail, so no over-read past the buffer; the scalar
  UTF-8 validator checks bounds and overlong/surrogate cases.
- **`src/schema.zig`** `validateNode` increments `depth` on every `$ref` hop and
  bails at `max_ref_depth` (default 64), so recursive/cyclic schemas terminate.
  (The `multipleOf`/`pattern` keyword *handlers* it calls are the source of
  SEC-0003/0005/0008/0010, not the recursion itself.)

---

## Net-new findings — appsec pass 2026-06-11

The following were added by an independent OWASP-2025 appsec review that confirmed
all of SEC-0001..SEC-0015 and found these additional defects not previously tracked
in this document. (See `APPSEC_REVIEW.md` for the full report, including the
memory-safety criticals — invalid-free / UAF / double-free — that this security
analysis originally missed but are tracked in `QUALITY_GAP_ANALYSIS.md` as
QUAL-0001/0002/0003/0011 and must be treated as security-critical.)

## SEC-0016: Parallel chunking silently drops the input tail and reads never-written results

- **Severity:** Medium
- **File:** src/parallel.zig:102 (`parallelProcessLines`), src/parallel.zig:199 (`parallelArrayProcess`), src/parallel.zig:268 (`parallelSum`); faulty tally at src/parallel.zig:129
- **Category:** correctness / dos (OWASP A04 Insecure Design, A10 Mishandling of Exceptional Conditions; CWE-457 use of uninitialized variable, CWE-755)
- **Status:** Closed (cycle 1)
- **Resolution:** All three chunkers (`parallelProcessLines`, `parallelArrayProcess`, `parallelSum`) now size chunks with **ceiling division** `(len + MAX_CHUNKS - 1) / MAX_CHUNKS` (floored at the per-function THRESHOLD) and the final chunk (`n == MAX_CHUNKS - 1`) extends to `len`, so every byte/line/element is assigned to exactly one chunk and processed — no more silently dropped tail. A `std.debug.assert(i == len)` after the chunk loop guarantees full coverage before any results are tallied. Because every result slot is now written by its owning chunk, the tally no longer reads never-written (uninitialized) `LineResult.success`/`bool` entries. Each chunk writes only its own disjoint results sub-slice and `wg.wait()` joins before the aggregation read, so there is no data race. New regression tests feed 2000 items (2000 % 64 == 16, the worst case) with the trailing entries deliberately invalid and a poisoned sentinel pre-fill, asserting the tail's invalidity is reported, every slot is overwritten in order, and `parallelSum` equals the sequential total.
- **Evidence:**

```zig
const chunk_size = @max(THRESHOLD, lines.len / MAX_CHUNKS);   // MAX_CHUNKS = 64
var n: usize = 0; var i: usize = 0;
while (i < lines.len and n < MAX_CHUNKS) {                     // loop capped at 64 chunks
    const end = @min(i + chunk_size, lines.len);
    chunks[n] = .{ .lines = lines[i..end], .results = results[i..end], ... };
    n += 1; i = end;
}
...
for (results) |r| { if (r.success) success_count += 1; }      // reads results[64*chunk_size .. len]
```

Integer truncation in `lines.len / MAX_CHUNKS` makes `64 * chunk_size < lines.len`
whenever `lines.len >= 1024` and is not a multiple of 64. The loop exits on the
`n < MAX_CHUNKS` cap with `i = 64 * (lines.len/64) < lines.len`, so the trailing
`lines.len mod 64` entries are **never assigned to a chunk and never processed**.
The final tally then iterates the entire `results` slice, reading those
never-written `LineResult.success` fields.

- **Why exploitable:** An attacker who controls the line/element count (e.g. JSONL
  splitting) submits any batch of >= 1024 lines whose count is not a multiple of 64
  (e.g. 2000 → 1984 processed, **16 lines silently skipped**). For callers that use
  `parallelProcessLines` to validate untrusted lines, up to 63 attacker lines per
  batch bypass validation; their `success` flag is whatever was in the caller's
  buffer. If the caller allocated `results` with `undefined`, reading the
  uninitialized `bool` is illegal behavior (safety-checked panic in Debug/ReleaseSafe).
  `parallelSum` (line 286 reads only `chunks[0..n]`) returns a wrong total for the
  same inputs.
- **Remediation:** Size chunks to cover the whole input, e.g.
  `chunk_size = (lines.len + MAX_CHUNKS - 1) / MAX_CHUNKS;` (ceiling division), or
  fold the remaining `[i..lines.len]` tail into the final chunk before submitting;
  `std.debug.assert(i == lines.len)` after the loop.
- **Acceptance criteria:** A test of `parallelProcessLines` with 2000 lines (results
  pre-filled with a sentinel) asserts every result is overwritten and every line is
  processed; a `parallelSum` of 2000 values equals the sequential sum.

## SEC-0017: JSONPath slice step accumulation overflows `i64` → panic

- **Severity:** Medium
- **File:** src/jsonpath.zig:445 (`executeQuery` `.slice` branch)
- **Category:** dos (OWASP A04 Insecure Design; CWE-190 Integer Overflow)
- **Status:** Closed (cycle 1)
- **Resolution:** The `.slice` branch no longer advances with the wrapping
  `i += step` continue-expression. Both the positive-step and the new
  negative-step loops advance with `i = std.math.add(i64, i, step) catch break;`,
  so `1 + maxInt(i64)` (or any overflowing step) terminates the loop cleanly
  instead of panicking. Test "jsonpath slice huge step does not panic (SEC-0017)"
  runs `$[1::9223372036854775807]` over a 5-element array and asserts the single
  matched element (`20`) is returned without a crash.
- **Evidence:**

```zig
const step = segment.slice_step orelse 1;   // i64 from parseInt(i64, ...), attacker-set
...
if (step > 0) {
    var i = start;
    while (i < end) : (i += step) {          // i + step overflows i64 in the increment expr
        try executeQuery(... arr[@intCast(i)] ...);
    }
}
```

`slice_start`, `slice_end`, and `slice_step` are parsed from the query string with
`std.fmt.parseInt(i64, ...)`, so `step` can be `maxInt(i64)`. This is **distinct**
from the already-tracked items (QUAL-0028 `step <= 0` silently empty; QUAL-0024
single-index `minInt(i64)` negation): it is an overflow inside the `step > 0` path.

- **Why exploitable:** A query such as `$[1:5:9223372036854775807]` (or
  `$[1::9223372036854775807]`) over an array of length >= 2 runs the body once at
  `i = 1`, then the `i += step` continue-expression computes `1 + maxInt(i64)`,
  which overflows → safety-checked panic in Debug/ReleaseSafe (DoS), UB in
  ReleaseFast. (`start = 0` happens to fit exactly; any clamped `start >= 1`
  triggers it.)
- **Remediation:** Make the advance overflow-safe:
  `i = std.math.add(i64, i, step) catch break;` (or compute the iteration count up
  front and bound it by `arr.len`).
- **Acceptance criteria:** `$[1::9223372036854775807]` against a 2+ element array
  returns the single matched element (or empty) without panicking.

## SEC-0018: JSON-LD `processContext` recursion over nested `@context` arrays is unbounded

- **Severity:** Medium
- **File:** src/jsonld.zig:686 (`.arr` branch), src/jsonld.zig:638 (`.str` loader branch)
- **Category:** dos (OWASP A04 Insecure Design; CWE-674 Uncontrolled Recursion)
- **Status:** Closed (cycle 1)
- **Resolution:** `processContext` now delegates to a private `processContextDepth(..., depth)` that returns `error.ContextDepthExceeded` once `depth` exceeds the new named constant `max_context_depth` (256, mirroring the parser's default `max_depth`). Both recursive sites — the nested-array branch and the `.str` document-loader branch (which terminates loader-resolution cycles) — increment `depth`. Test "processContext rejects deeply nested @context arrays (SEC-0018)" builds a 5000-deep `[[[[ {} ]]]]` context and asserts `error.ContextDepthExceeded` instead of a stack-overflow crash.
- **Evidence:**

```zig
.arr => |arr| {
    var current = result;
    for (arr, 0..) |ctx, i| {
        const processed = try self.processContext(current, ctx);   // recurses per nesting level
        ...
    }
},
```

`Processor` has no depth counter anywhere; `processContext` is invoked from
`expand`/`compact`/`flatten`/`frame` on attacker JSON-LD. This is **not** covered by
the QUALITY recursion item (QUAL-0027 lists `expandInternal`/`compactInternal`/
`frameInternal`, not `processContext`).

- **Why exploitable:** A document `{"@context":[[[[ … ]]]]}` with deeply nested
  context arrays drives native recursion one frame per level until the thread stack
  overflows and the process crashes (SIGSEGV). The `.str` → `document_loader`
  branch (line 638) can additionally recurse without bound if a loader returns a
  context that is itself a URL string (loader cycle).
- **Remediation:** Thread a `depth` argument through `processContext` (and the other
  JSON-LD recursive helpers) checked against a configurable limit; reject
  loader-resolution cycles.
- **Acceptance criteria:** Expanding a document with a 100000-deep nested
  `@context` array returns an error instead of crashing.

## SEC-0019: `generateNodeMap` deep-clones per ancestor (O(n²) memory) and leaks on duplicate `@id`

- **Severity:** Medium
- **File:** src/jsonld.zig:956 (deep clone), src/jsonld.zig:962 (descendant recursion), src/jsonld.zig:957 (`put` overwrite)
- **Category:** dos / memory-leak (OWASP A04 Insecure Design; CWE-1050 Excessive Allocation, CWE-401 Missing Release of Memory)
- **Status:** Closed (cycle 1)
- **Resolution:** The duplicate-`@id` leak (mandatory) is fixed: `generateNodeMap` now inserts via `getOrPut`; on a collision it frees the just-allocated key and the prior owned value before storing the new one, so no key/subtree is orphaned. Ownership-transfer `errdefer`s are scoped so they cannot double-free during the subsequent nested recursion. Test "generateNodeMap duplicate @id does not leak (SEC-0019)" runs two same-`@id` nodes leak-clean under `std.testing.allocator` and asserts a single surviving entry. The O(n²) deep-clone reduction is **deferred (best-effort)**: per-ancestor cloning still occurs; the mandatory leak is closed, and a configurable bound on overall structural recursion is tracked under QUAL-0027. The depth bound on `processContext` (SEC-0018) already caps unbounded context nesting.
- **Evidence:**

```zig
const value = try cloneValue(self.allocator, element);   // deep clone of the WHOLE subtree
try node_map.put(key, value);
...
if (member.v == .obj or member.v == .arr) {
    try self.generateNodeMap(member.v, node_map, active_graph);   // clones descendants AGAIN
}
```

`flatten()` calls `generateNodeMap`, which deep-clones the entire current element
into the node map and then recurses into each nested object/array, deep-cloning
those same descendant subtrees again as separate entries.

- **Why exploitable:** A linear `@id` chain
  `{"@id":1,"x":{"@id":2,"x":{"@id":3, …}}}` of depth N produces ~N²/2 cloned bytes
  — quadratic memory from a linear document (algorithmic-complexity DoS). Separately,
  a duplicate `@id` makes `node_map.put` overwrite the existing entry, leaking the
  prior key dupe and the prior cloned subtree (the `deinit` only frees surviving
  entries); repeated duplicate ids with large payloads leak unboundedly.
- **Remediation:** Store references / move ownership instead of deep-cloning per
  ancestor; on duplicate `@id`, merge into the existing node (and free the loser)
  rather than overwriting.
- **Acceptance criteria:** Flattening a depth-N `@id` chain uses O(n) (not O(n²))
  memory; a document with duplicate `@id`s runs leak-clean under
  `std.testing.allocator`.

## SEC-0020: U+2028 / U+2029 emitted raw → JS string-literal breakout; escape path uses non-validating decoder

- **Severity:** Low
- **File:** src/emitter.zig:259/288 (`emitString`), src/emitter.zig:273 (`decodeUtf8`), src/encode.zig:639 (encoder string path)
- **Category:** injection / output-encoding (OWASP A03 Injection-adjacent; CWE-79 / CWE-116 Improper Encoding)
- **Status:** Closed (cycle 1)
- **Resolution:** Every string-emit path (`emitter.emitString`, the streaming `Encoder.writeStringValue`, and `encode.encodeString` / `encodeStringContents`) now decodes each multi-byte sequence through a shared validating `decodeScalar` helper that reuses `unicode.isValidUtf8Seq` (which rejects surrogates, overlongs, and `> 0x10FFFF`). U+2028 and U+2029 are now **always** escaped to `` / `` regardless of `escape_non_ascii` (closing the JS string-literal / JSONP breakout), and malformed sequences now emit a `�` replacement escape instead of raw lead bytes or a malformed surrogate escape. Ordinary valid non-ASCII still passes through raw by default (no normal-JSON regression). New tests cover U+2028/2029 escaping (stringify, streaming encoder, encode) and invalid-UTF-8 replacement on the escape path.
- **Evidence:**

```zig
} else if (c >= 0x80 and self.options.escape_non_ascii) {
    ... const cp = unicode.decodeUtf8(seq) catch { ... };   // local decodeUtf8 does NOT reject surrogates / >0x10FFFF
    ...
} else {
    try self.writer.writeByte(c);   // U+2028 (E2 80 A8) / U+2029 pass through verbatim
}
```

All control characters `0x00`–`0x1F` are correctly escaped (verified — no NUL or
control-character injection). However U+2028 / U+2029 are `>= 0x80` and, unless
`escape_non_ascii` is set, fall through to the raw-byte branch.

- **Why exploitable:** U+2028/U+2029 are valid in JSON strings but terminate a
  JavaScript string literal. When library output is embedded in an HTML `<script>`
  block or served as JSONP, an attacker string containing U+2028 can break out of
  the JS string context (XSS-class). Additionally, in the `escape_non_ascii` path
  the local `unicode.decodeUtf8` (unlike `std.unicode.utf8Decode`) does not reject
  surrogate code points or values `> 0x10FFFF`, so a hand-built `Value` carrying a
  4-byte lead up to `0xF4` produces malformed `\uXXXX` surrogate escapes (interop /
  correctness, not memory-unsafe — the `@intCast` to `u16` stays in range).
- **Remediation:** Always escape U+2028/U+2029 as ``/`` regardless of
  `escape_non_ascii`; validate the decoded code point (reject surrogates and
  `> 0x10FFFF`) before emitting, or use the validating `std.unicode.utf8Decode`.
- **Acceptance criteria:** Stringifying a string containing U+2028 yields ``;
  a value with an out-of-range code point either errors or emits a replacement,
  never a malformed surrogate escape.

## SEC-0021: Serialization and clone tree-walkers recurse with no depth bound

- **Severity:** Medium
- **File:** src/emitter.zig:329 (`emitValue`), src/encode.zig:1022 (`encodeJsonValue`), src/unmarshal.zig:735 (`cloneValue`), src/unmarshal.zig:706 (`freeClonedValue`)
- **Category:** dos (OWASP A04 Insecure Design; CWE-674 Uncontrolled Recursion)
- **Status:** Closed (cycle 1)
- **Resolution (unmarshal):** `cloneValue`/`freeClonedValue` thread a structural `depth` bounded by a new `max_value_depth` constant (256, matching the parser/CBOR `max_depth`). `cloneValueDepth` returns `error.DepthLimit` past the bound (with leak-safe partial-clone cleanup); `freeClonedValueDepth` caps recursion to avoid native-stack overflow.
- **Resolution (serialization):** The serialization walkers now thread a `depth` counter bounded by a new `max_serialize_depth` constant (256) declared in each of `src/emitter.zig` and `src/encode.zig`. `emitValue`, `encodeValue`, and `encodeJsonValue` return `error.DepthLimit` once depth exceeds the bound, so `stringify` / `debugJson` / `encode` of a programmatically built ~261-deep array now error instead of overflowing the native stack. New tests build an over-bound array via an arena and assert `error.DepthLimit` from `stringify`, `debugJson`, and `encode`, plus a within-bound tree still serializes.
- **Evidence:**

```zig
fn emitValue(a, buf, v, debug_mode) !void {
    switch (v) {
        .arr => |arr| { for (arr) |item| try emitValue(a, buf, item, debug_mode); },  // no depth bound
        .obj => |obj| { for (obj) |m| { ...; try emitValue(a, buf, m.v, debug_mode); } },
        ...
    }
}
```

None of the serialization/clone walkers track recursion depth. These are reachable
from the public `stringify`/`debugJson`/`encode`/`unmarshal` (`.unknown`-capture
clone) APIs. This extends the recursion class of QUAL-0027 (which lists schema /
jsonld / patch walkers) to the serialization and clone paths, which QUAL-0027 does
not cover.

- **Why exploitable:** For parser-produced values this is bounded by
  `ParseOptions.max_depth` (256), but a hand-constructed `Value`, or a tree obtained
  from a path that does not apply the parser cap (e.g. CBOR with a raised
  `max_depth`, or any caller-built `Value`), passed to `stringify`/`encode`/clone
  overflows the native stack and crashes the process.
- **Remediation:** Thread a structural depth counter through `emitValue`,
  `encodeJsonValue`, `cloneValue`, and `freeClonedValue`, returning an error past a
  configurable limit (consistent with the parser's `max_depth`).
- **Acceptance criteria:** `stringify` / `encode` / clone of a programmatically built
  1e6-deep array returns an error rather than crashing.

---

## Net-new findings — cycle-2 re-review 2026-06-11

Cycle-2 verified all of SEC-0001..SEC-0021 against the post-remediation code and
confirmed every `Closed (cycle 1)` resolution is real and complete (depth bounds,
checked arithmetic, the regex Pike-NFA global budget + `{n,m}` cap, the CBOR
length/leak/depth fixes, the parser SIMD no-escape fast-path bounds, async number
ownership, time range validation, JSONPath overflow-safe slice advance). The
following are **new** defects introduced or left by the cycle-1 changes.

## SEC-0022: Reader-path `Number.lexeme` is a dangling pointer into the reused/freed number buffer

- **Severity:** High
- **File:** src/tokenizer.zig:622 (`parseNumberToken` sets `.lexeme = lexeme`),
  fed by the reader `scanNumber` returns at src/tokenizer.zig:1424, 1447, 1473
  (`.bytes = self.number_buffer.items`); buffer cleared at src/tokenizer.zig:1393
  (`number_buffer.clearRetainingCapacity()`) and freed at src/tokenizer.zig:1086
  (`number_buffer.deinit`); reader entry src/tokenizer.zig:1503
  (`parseNumberToken(tokenizer.allocator, token.bytes)`).
- **Category:** memory-safety (use-after-free / dangling pointer) — CWE-416,
  CWE-825. Regression introduced by the SEC-0014 / GAP-0001 ownership change.
- **Status:** Closed (cycle 2)
- **Resolution:** `parseNumberToken` now **dupes the lexeme into owned memory**
  (a distinct allocation from `digits`), so every `Number` returned from
  `readValue`/`readValueFromReader` fully owns both its `lexeme` and `digits`
  bytes and outlives the tokenizer — the reader path's `lexeme` no longer aliases
  the ephemeral `number_buffer` that `clearRetainingCapacity()` rewrites on the
  next number and `deinit` frees. `freeValue` (`.num` arm) now frees **both**
  `lexeme` and `digits`; because they are two separate `allocator.dupe`
  allocations (never an interior alias of one another), each is freed exactly
  once with no double-free. An `errdefer` frees the duped lexeme if the
  subsequent `digits` dupe OOMs. The in-memory path is unchanged behaviorally
  (its borrow into caller-owned input was already sound) but now also owns its
  lexeme, keeping a single uniform ownership contract. Verified under
  `std.testing.allocator`: "readValueFromReader owns each number lexeme
  (SEC-0022)" reads `[1.5,2.5,3.5]` with a 4-byte buffer (forcing buffer reuse)
  and asserts each element's `lexeme` is its own bytes and does not alias the
  number buffer; "readValueFromReader number lexeme survives tokenizer deinit
  (SEC-0022)" `deinit`s the tokenizer *before* reading the lexemes and asserts
  the bytes are intact (the canonical UAF-on-serialize exploit). Before the fix
  these read `"3.5"` (corruption) and poisoned/freed bytes (UAF) respectively.
- **Evidence:**

```zig
// tokenizer.zig:507-509 — freeValue, the cycle-1 contract:
//   "parseNumberToken now owns the digit buffer; lexeme is a borrowed slice
//    into the tokenizer input/number buffer and is not freed."
.num => |n| allocator.free(n.digits),

// tokenizer.zig:618-626 — parseNumberToken: digits is duped (owned) but
// lexeme is stored borrowed:
const digits = allocator.dupe(u8, normalized) catch return error.OutOfMemory;
...
return .{ .lexeme = lexeme, .sign = sign, .digits = digits, .exp10 = exp10 };

// tokenizer.zig:1424 (reader scanNumber) — token.bytes aliases the buffer:
.bytes = self.number_buffer.items,
// tokenizer.zig:1393 — cleared at the start of EVERY number scan:
self.number_buffer.clearRetainingCapacity();
```

On the **in-memory** path `token.bytes = self.input[num_start..self.pos]`
(tokenizer.zig:464) aliases the caller-owned input, which outlives the value, so
the borrow is safe. On the **reader** path `token.bytes` aliases
`number_buffer.items`, which is `clearRetainingCapacity()`'d and overwritten on
the next number token and `deinit`'d when the tokenizer is destroyed. The
cycle-1 fix duped `digits` to make it owned but left `lexeme` borrowing this
ephemeral buffer.

- **Why exploitable:** `json.readValueFromReader` over `[1.5, 2.5]` decodes the
  first number (`arr[0].num.lexeme` → buffer), then `readArrayFromReader` calls
  `next()` for the second number, which `clearRetainingCapacity()`s and
  rewrites the buffer — so `arr[0].num.lexeme` now reads `"2.5"` (corruption),
  and after the tokenizer is `deinit`'d every reader-produced number's `lexeme`
  is freed memory. The serializers read `lexeme` directly
  (`emitter.zig:182,347,370`; `encode.zig:788,1072`), so `stringify`/`encode`/
  `debugJson` of any value obtained from `readValueFromReader` emits corrupted
  bytes or reads freed heap (UAF). Single untrusted stream → use-after-free.
- **Remediation:** On the reader path, dupe the lexeme too (own it exactly like
  `digits`) and free it in `freeValue` for reader-produced values; or set
  `.lexeme = digits` (alias the owned buffer) so it is never the ephemeral
  number buffer. Do not change the in-memory path (its borrow is sound). If a
  unified `freeValue` must serve both paths, track lexeme ownership explicitly.
- **Acceptance criteria:** Under `std.testing.allocator`, build a `Value` from
  `readValueFromReader` of `[1.5, 2.5]`, `deinit` the tokenizer, then `stringify`
  the value: it must emit `[1.5,2.5]` byte-exact with no UAF/leak. A test that
  reads `arr[0].num.lexeme` after the second number is decoded must still see
  `"1.5"`.

## SEC-0023: `isMultipleOf` fast/slow paths assume digit-only `digits`; CBOR-decoded floats/NaN/Infinity underflow `(c - '0')` → panic / validation bypass

- **Severity:** Medium
- **File:** src/number.zig:217 (u64 fast-path hot loop `(c - '0')`),
  src/number.zig:315 (`setFromDecimal` big-int fallback `c - '0'`), reached from
  src/schema.zig:1167 (`isMultipleOf(num, mult)`); non-digit `digits` produced by
  src/cbor.zig:835/839/842 (`"NaN"`/`"Infinity"`) and src/cbor.zig:849-853 /
  1482/1490/1498 (float `bufPrint("{d}")` yields `.`/`e`).
- **Category:** dos (panic) / validation-bypass — CWE-191 (integer underflow),
  CWE-754. The cycle-1 rewrite of `isMultipleOf` (SEC-0003/0010) made this
  digit-only loop the primary path while marking the finding Closed, but never
  enforced the `digits`-is-decimal-only invariant that CBOR violates.
- **Status:** Closed (cycle 2)
- **Resolution:** Both halves of the recommended fix were applied.
  (1) **`isMultipleOf` is now defensive** (src/number.zig): a new
  `isDecimalDigits` helper gates the modulus loops — if either `n.digits` or
  `div.digits` contains a non-`[0-9]` byte the function short-circuits to
  `false` ("not a multiple") *before* the `(c - '0')` fast path, big-int
  fallback (`setFromDecimal`/`:315`), and `stringToU64Checked`. A NaN/Infinity
  sentinel mantissa, a fractional `"3.14"`, or a scientific `"1.5e20"` can no
  longer underflow `u8` (no Debug/ReleaseSafe panic) or compute a bogus modulus
  (no ReleaseFast bypass). (2) **CBOR float producers are normalized**
  (src/cbor.zig): every float path (in-memory `Decoder.floatToValue` and
  `StreamingDecoder.decodeSimpleOrFloat`, half/single/double) now routes through
  a shared `floatToNormalizedValue`, which keeps heap-owned `"NaN"`/`"Infinity"`
  sentinel lexemes but runs finite floats through `number.parseNumber` so
  `.digits` is decimal-only with the scale folded into `exp10` — exactly the
  canonical-parser shape. `freeValue` was updated with a `sliceAliases` check so
  the now-distinct normalized `digits` allocation is freed without double-freeing
  the aliased integer/NaN/Infinity case. The CBOR encoder still round-trips via
  the preserved human `lexeme`. Verified by "isMultipleOf - non-digit mantissa
  does not panic (SEC-0023)" (number.zig) and "decode CBOR float multipleOf is
  panic-safe and correct (SEC-0023)" + "decode CBOR float normalizes digits to
  decimal-only (SEC-0023)" (cbor.zig): decoded `4.0 isMultipleOf 2 == true`,
  `3.5 isMultipleOf 2 == false`, and NaN/±Infinity `isMultipleOf` anything ==
  `false`, all with no panic in Debug and ReleaseSafe.
- **Evidence:**

```zig
// number.zig:215-222 — new u64 fast path, no digit validation:
var r: u64 = 0;
for (n.digits) |c| {
    r = @intCast((@as(u128, r) * 10 + (c - '0')) % div_val);  // c may be '.', 'e', 'N'…
}
// number.zig:315 — big-int fallback, same assumption:
try m.addScalar(m, @as(u64, c - '0'));

// cbor.zig:835 — NaN sets digits to "NaN":
return .{ .num = .{ .lexeme = lexeme, .sign = 1, .digits = lexeme, .exp10 = 0 } }; // lexeme = "NaN"
// cbor.zig:849-853 — finite float digits = bufPrint("{d}", f64)  → e.g. "3.14", "1.5e20"
```

`json.validate(a, schema, inst, o)` (src/json.zig:490) accepts an arbitrary
`Value`. A CBOR-decoded number reaches `validateNumber` → `isMultipleOf` whenever
the schema has `multipleOf` (no `isInteger` guard at schema.zig:1166-1170). For
`digits = "NaN"`, `'N' - '0' = 0x4E - 0x30 = 30` (no underflow but a nonsense
modulus → wrong result); for `digits = "3.14"`, `'.' - '0' = 0x2E - 0x30`
underflows `u8` → **safety-checked panic** in Debug/ReleaseSafe, UB/wrong result
in ReleaseFast.

- **Why exploitable:** A service that `cborDecode`s untrusted CBOR and validates
  the result against a schema containing `multipleOf` crashes (DoS) on any
  fractional or NaN/Infinity CBOR number, or — in ReleaseFast — computes a bogus
  modulus and accepts/rejects values incorrectly (validation bypass). The JSON
  parser path is unaffected because `parseNumber` guarantees decimal-only
  `digits`; the defect is the unenforced cross-producer invariant.
- **Remediation:** Make `isMultipleOf` defensive: short-circuit (return `false`,
  i.e. "not a multiple") when `n.digits` or `div.digits` contains a non-`[0-9]`
  byte, or when the number is non-finite (NaN/Infinity). Better, normalize the
  CBOR float producer so `digits` is always decimal-only with `exp10` carrying
  the scale (mirroring `number.parseNumber`), and treat NaN/Infinity as an
  explicit non-numeric kind that schema numeric keywords reject up front.
- **Acceptance criteria:** Validating a CBOR-decoded `3.14`, `NaN`, and
  `Infinity` against `{"type":"number","multipleOf":2}` returns a defined result
  (not a multiple) with no panic in Debug/ReleaseSafe.

## SEC-0024: Reader-stream `Token.offset` (`u32`) and `line`/`col` (`u32`) overflow on >4 GiB streams → panic

- **Severity:** Low
- **File:** src/tokenizer.zig:48 (`offset: u32`), :46 (`col: u32`), :44 (`line: u32`);
  reader token returns at src/tokenizer.zig:1108 (`.offset = @intCast(self.total_read)`),
  1120-1476; reader `col`/`line` increments at src/tokenizer.zig:1219-1222
  (`self.col += 1` / `self.line += 1`).
- **Category:** dos (panic) — CWE-190 (integer overflow). Pre-existing field
  widths; reachable specifically because the cycle-1 SEC-0002 work enabled
  bounded, indefinitely-long streaming reads from an attacker Reader.
- **Status:** Closed (cycle 2)
- **Resolution:** `Token.offset`, `Token.line`, and `Token.col` were **widened
  from `u32` to `u64`**, as were the in-memory `Tokenizer.line`/`col`, the reader
  `ReaderTokenizer.line`/`col`, and the `scanString`/`scanTrue`/`scanFalse`/
  `scanNull`/`scanNumber` `start_line`/`start_col` parameters on both paths.
  `total_read` was already `usize`, so `.offset = @intCast(self.total_read)` is
  now a widening `usize`→`u64` cast that cannot panic on 64-bit (and fits on
  32-bit), and the per-byte `self.col += 1` / `self.line += 1` increments no
  longer overflow on a >4 GiB single line. Widening was the minimal clean fix and
  did not ripple beyond the tokenizer (the parser does not consume these reader
  fields). Public API stays source-compatible (the fields only grew). Verified by
  "Token offset/line/col are wide enough for >4GiB streams (SEC-0024)", which
  constructs a token with `offset`/`line`/`col` values past `maxInt(u32)` and
  drives a reader whose `total_read` is pre-set beyond 4 GiB, asserting the next
  token's offset emits without a checked-illegal-cast panic.
- **Evidence:**

```zig
// tokenizer.zig:48 — Token.offset is u32, but pos/total_read are usize:
offset: u32,
// tokenizer.zig:1108 — reader path casts the running stream offset:
.offset = @intCast(self.total_read),   // total_read: usize, panics once > maxInt(u32)
// tokenizer.zig:1219-1222 — per-byte u32 increments on the reader path:
self.col += 1;                          // overflows at 2^32 cols on one line
```

- **Why exploitable:** The in-memory path is bounded by `ParseOptions.max_bytes`,
  but `readValueFromReader` consumes an attacker-controlled Reader with no byte
  cap. After the stream passes 4 GiB (`total_read > maxInt(u32)`), the next
  token's `@intCast(self.total_read)` to `u32` is a checked illegal cast →
  process abort (DoS) in Debug/ReleaseSafe (UB in ReleaseFast). The `col`/`line`
  `+= 1` increments overflow on a single >4 Gi-byte line slightly earlier. An
  attacker streaming a multi-GB whitespace/array prefix crashes the consumer
  before a complete document is ever delivered.
- **Remediation:** Widen `Token.offset`/`line`/`col` to `u64`/`usize`, or
  saturate (`std.math.cast(u32, x) orelse maxInt(u32)`) and use `+|=` for the
  increments; alternatively impose a configurable byte budget on the reader path.
- **Acceptance criteria:** A reader tokenizer that has consumed > 4 GiB returns
  tokens (or a defined limit error) without panicking on the offset cast or the
  `col`/`line` increment.

---

## Net-new findings — appsec CYCLE-2 pass 2026-06-11

The following were found by an independent OWASP-2025 + memory-safety re-review of
the cycle-1 remediation diff (`284b139..HEAD`, +4285/-785 across `src/`). The
cycle-1 High-severity fixes were all independently re-confirmed sound (see the
`APPSEC_REVIEW.md` Cycle-2 addendum). These four are defects **introduced by the
cycle-1 rewrites** (SEC-0025/0026/0027) or a **fail-open gap the cycle-1 fix did not
close** (SEC-0028). The rewrites — the regex Pike-NFA + alternation/groups rewrite
and the serialization depth-bound work — were, as expected, the highest new-vuln
risk surface.

## SEC-0025: Nested bounded quantifiers multiply at compile time → ~40 GB instruction allocation

- **Severity:** High
- **File:** src/regex_ecma262.zig:287 (`applyBounded`, clone loops :335-349); no
  total-instruction ceiling in `compilePattern` (src/regex_ecma262.zig:515); reached
  from src/schema.zig:401 (`pattern`) and :457 (`patternProperties`).
- **Category:** dos / resource-exhaustion (OWASP A04 Insecure Design; CWE-1333
  ReDoS-adjacent / CWE-400 Uncontrolled Resource Consumption)
- **Status:** Closed (cycle 2)
- **Resolution:** Added a global program-size ceiling `max_program_insts =
  100_000` (src/regex_ecma262.zig) enforced **during** expansion: every fragment
  merge funnels through `Frag.concat`, which now rejects with
  `error.InvalidPattern` once the accumulated instruction count exceeds the
  ceiling (plus a final guard in `compilePattern`). Nested bounded quantifiers
  are therefore caught at the *second* nesting level — after at most ~2x the
  ceiling of transient allocation — instead of expanding to ~10^9 instructions.
  Verified by test `regex nested bounded quantifier total cap (SEC-0025)`
  (`(((a{1000}){1000}){1000})` and `((a{1000}){1000})` → `error.InvalidPattern`)
  and `regex bounded nesting within cap still compiles and matches (SEC-0025)`
  (`^(a{50}){50}$`, `a{5}`, `^(ab|cd){3}$` still compile and match).
- **Why net-new:** At base `284b139`, bounded repetition repeated only the **single
  last instruction** (`last_inst`) and `(`/`)`/`|` were inert "simplified handling"
  no-ops, so a group could not compose a fragment and `{n}` could not multiply. The
  cycle-1 rewrite (commit `902e5c8`, "alternation+groups") introduced real group
  fragments plus `cloneFrag`/`concat` composition — correct ECMA-262 behavior, but
  it makes nested `{n}` quantifiers multiply.
- **Evidence:**

```zig
// applyBounded clones the ENTIRE inner fragment `min` (+ optional) times:
for (0..min) |_| {
    var copy = try self.cloneFrag(atom);   // deep-copies all of `atom`'s instructions
    try out.concat(self.a, &copy);
}
const optional = max - min;
for (0..optional) |_| {
    var copy = try self.cloneFrag(atom);
    var opt = try self.applyOptional(&copy);
    try out.concat(self.a, &opt);
}
```

`max_repeat = 1000` (src/regex_ecma262.zig:72) is checked only on the **per-quantifier
digit value** (`if (min > max_repeat) ...`, :297/:311), never on the cumulative emitted
instruction count. There is no ceiling in `compilePattern` (the only post-parse work is
appending one `match_end`, :523).

- **Why exploitable:** A schema `pattern` of `(((a{1000}){1000}){1000})` (~25 bytes)
  expands `1000 → 10⁶ → 10⁹` `Instruction` structs (~40 bytes each → ~40 GB) through
  the schema arena allocator **before** `executeMatch` / the global step budget ever
  runs (the budget bounds match-time work, not compile-time expansion). Even the
  two-level `(a{1000}){1000}` (~10⁶ instructions, tens of MB) is a cheap amplifier.
  Trivial remote DoS against any service compiling an attacker-supplied `pattern` /
  `patternProperties`.
- **Remediation:** Track a running total instruction count across all
  `concat`/`cloneFrag` operations (or check `out.len()` after each expansion in
  `applyBounded`, and a program-wide budget in `compilePattern`) and return
  `error.InvalidPattern` once a hard ceiling (e.g. `max_repeat`, or a few × 10⁴) is
  exceeded.
- **Acceptance criteria:** `Regex.compile("(((a{1000}){1000}){1000})", a)` returns
  `error.InvalidPattern` in O(1) memory; `(a{50}){50}` still compiles and matches.

## SEC-0026: Streaming `Encoder.writeValue` recurses with no depth bound (incomplete SEC-0021 fix)

- **Severity:** Medium
- **File:** src/emitter.zig:178 (`Encoder.writeValue`, recursive calls :187 array,
  :195 object); public via src/json.zig:232-237 (`StreamingEncoder` / `streamingEncoder`).
- **Category:** dos (OWASP A04 Insecure Design; CWE-674 Uncontrolled Recursion)
- **Status:** Closed (cycle 2)
- **Resolution:** Threaded a structural `depth` counter through the streaming
  `Encoder.writeValue` (src/emitter.zig) via an internal `writeValueDepth`
  worker (public `writeValue` signature unchanged) and added `DepthLimit` to the
  encoder's `Error` set. The worker returns `error.DepthLimit` once `depth >
  max_serialize_depth` (256) before recursing into `.arr`/`.obj`, matching the
  buffered `emitValue` bound (SEC-0021). Verified by tests
  `streaming encoder depth-bounds a maliciously deep value (SEC-0026)`
  (a `max_serialize_depth + 5`-deep array → `error.DepthLimit`, no crash) and
  `streaming encoder within depth bound still succeeds (SEC-0026)`.
- **Why net-new:** SEC-0021 (commit `c658e24`) added `max_serialize_depth` (256) +
  `error.DepthLimit` to the buffered `emitValue` (src/emitter.zig:365) and
  `encode.encodeJsonValue` walkers, and the `unmarshal` clone/free walkers — but the
  **streaming** `emitter.Encoder.writeValue` is a separate `Value` walker that was not
  touched. `self.depth` is maintained by `beginArray`/`beginObject` (src/emitter.zig:76,99)
  purely for indentation and is **never** compared against `max_serialize_depth`.
- **Evidence:**

```zig
pub fn writeValue(self: *Self, value: Value) Error!void {   // no depth check
    switch (value) {
        .arr => |arr| { try self.beginArray(); for (arr) |item| try self.writeValue(item); ... },
        .obj => |obj| { try self.beginObject(); for (obj) |m| { ...; try self.writeValue(m.v); } ... },
        ...
    }
}
```

- **Why exploitable:** `json.streamingEncoder(a, writer, .{}).writeValue(v)` on a
  hand-built or CBOR-decoded (raised-`max_depth`) `Value` nested ~300 deep overflows the
  native stack → SIGSEGV / panic. Parser-produced trees are bounded by `max_depth=256`,
  but the public streaming-encoder API accepts any `Value`, exactly the gap SEC-0021 was
  meant to close for serialization.
- **Remediation:** Add `if (self.depth > max_serialize_depth) return error.DepthLimit;`
  at the top of `writeValue` (the `error.DepthLimit` is already in the `Error` set), or
  thread an explicit structural depth counter as `emitValue` does.
- **Acceptance criteria:** `streamingEncoder(...).writeValue` of a ~261-deep array
  returns `error.DepthLimit` rather than crashing; a within-bound tree still encodes.

## SEC-0027: Regex compiler recursive descent has no depth bound → stack overflow on nested groups

- **Severity:** Medium
- **File:** src/regex_ecma262.zig:145 (`parseAlternation`), :208 (`parseConcat`),
  :370 (`parseAtom` — recurses into `parseAlternation` for `(`); reached from
  src/schema.zig:401/:457.
- **Category:** dos / resource-exhaustion (OWASP A04 Insecure Design; CWE-674
  Uncontrolled Recursion)
- **Status:** Closed (cycle 2)
- **Resolution:** Threaded a `depth` counter through `Parser`
  (src/regex_ecma262.zig), incremented in `parseAtom`'s `(` branch *before*
  recursing into `parseAlternation` and bounded by `max_parse_depth = 256`.
  Group nesting past the bound returns `error.InvalidPattern` before any further
  recursion, so the native stack cannot overflow. Verified by test
  `regex deep group nesting rejected (SEC-0027)` (100k nested `(` →
  `error.InvalidPattern`, no crash) and `regex modest group nesting still
  compiles (SEC-0027)` (`(((((abc)))))` still compiles and matches).
- **Why net-new:** At base `284b139` the parser was a flat byte loop with `(`/`)`
  treated as inert no-ops (no nesting). The cycle-1 rewrite made the compiler a proper
  recursive-descent parser (`parseAtom` recurses into `parseAlternation` on `(`,
  src/regex_ecma262.zig:387) with **no depth counter** anywhere.
- **Evidence:**

```zig
fn parseAtom(self: *Parser) ParseError!Frag {
    switch (c) {
        '(' => {
            ...
            var inner = try self.parseAlternation();   // unbounded recursion per group level
            ...
```

- **Why exploitable:** An attacker `pattern` of `N` nested groups (`"(" ** N ++ "a" ++ ")" ** N`)
  drives one `parseAtom`→`parseAlternation`→`parseConcat`→`parseQuantified`→`parseAtom`
  cycle per level; a few tens of thousands of `(` overflow the thread stack at
  `Regex.compile` time (before matching). DoS from a small schema `pattern`.
- **Remediation:** Thread a `depth` field through `Parser` (incremented in `parseAtom`'s
  `(` branch) checked against a configurable limit (e.g. 256, matching the parser's
  `max_depth`); return `error.InvalidPattern` past it.
- **Acceptance criteria:** `Regex.compile("(" ** 100000 ++ "a" ++ ")" ** 100000, a)`
  returns `error.InvalidPattern` instead of crashing; small nested groups still compile.

## SEC-0028: Schema `$ref` depth cap fails OPEN → validation bypass

- **Severity:** Low
- **File:** src/schema.zig:1070 (`validateNode`: `if (depth > ctx.opts.max_ref_depth) return;`)
- **Category:** correctness / validation-bypass (OWASP A04/A10; CWE-755 Improper
  Handling of Exceptional Conditions)
- **Status:** Closed (cycle 2)
- **Resolution:** Replaced the bare `return;` at the `$ref` depth cap in
  `validateNode` (src/schema.zig) with a fail-CLOSED `addError(inst_ptr,
  node.location, "$ref", "max $ref depth exceeded")` followed by `return;`, so a
  `$ref`/`$dynamicRef` chain truncated at `max_ref_depth` records an error
  (verdict `ok = false`) exactly like the cycle-1 unresolved-`$ref` branch
  (QUAL-0009) — instead of silently dropping the deeper constraints. The cycle-1
  unresolved-`$ref` fail-closed logic was left untouched. Verified by test
  `$ref depth cap fails closed (SEC-0028)` (a self-referential `allOf`/`$ref`
  string schema applied to `123` with `max_ref_depth = 8` → `ok == false`).
- **Pre-existing context:** Present at base `284b139:src/schema.zig:1058`, but
  it **contradicted the cycle-1 fail-closed `$ref` claim** (QUAL-0009 / `APPSEC_REVIEW.md`
  §4 "schema `$ref` recursion … bounded"), so it was recorded here as a distinct gap.
- **Evidence:**

```zig
fn validateNode(ctx: *ValidationContext, inst: Value, node: *const SchemaNode, inst_ptr: []const u8, depth: u16) !void {
    if (depth > ctx.opts.max_ref_depth) return;   // bare return, NO addError → fail OPEN
    ...
    if (node.ref) |ref| {
        if (ctx.getCachedRef(ref, node.base_uri)) |ref_node| {
            try validateNode(ctx, inst, ref_node, inst_ptr, depth + 1);
        } else {
            try ctx.addError(...);                 // cycle-1 fixed the *unresolved* branch only
        }
    }
}
```

The cycle-1 QUAL-0009 work made the **unresolved-`$ref`** branch fail closed
(`addError`), but the **depth-exhausted** branch (`:1070`) still returns with no error,
so any subschema reached past `max_ref_depth` (default 64) is skipped and contributes
zero errors. (Note: `depth` is incremented **only** on the two `$ref`/`$dynamicRef` hops,
:1087/:1097; the ~15 structural recursion sites pass `depth` unchanged, so the cap is a
`$ref`-chain cap, not a structural-nesting cap — the structural-recursion DoS facet
overlaps SEC-0021 / QUAL-0027's systemic-depth gap and is not re-numbered here.)

- **Why exploitable:** A self-referential `$ref` cycle whose mandatory constraints sit
  below depth 64 —
  `{"$defs":{"a":{"allOf":[{"type":"string"},{"$ref":"#/$defs/a"}]}},"$ref":"#/$defs/a"}` —
  validates instance `123` (a number) with **zero errors** once the cycle exceeds the cap:
  the deep `type:string` constraint is silently dropped. A crafted schema can thus make
  invalid instances pass.
- **Remediation:** Make the depth-cap path record an error (`addError(... "$ref",
  "max $ref depth exceeded")`) or return `error.MaxRefDepthExceeded`, so truncation fails
  closed exactly like the unresolved-`$ref` branch.
- **Acceptance criteria:** Validating the cyclic-`$ref` schema above against a
  type-violating instance yields `ok = false`.

---

## CYCLE-3 verification — re-review 2026-06-11

Independent adversarial re-review of the cycle-2 fix batch (`git diff 80a6aaa..HEAD --
src/*.zig`; files: async, cbor, emitter, number, parser, regex_ecma262, schema,
tokenizer). Threat model unchanged (untrusted input to parser/serializer). Result:
**CLEAN — all 7 cycle-2 closures verified, no new findings.** Full suite `zig build
test` passes (exit 0, Zig 0.16.0).

Verification detail:

- **SEC-0022 (reader number lexeme ownership).** VERIFIED. `parseNumberToken`
  (tokenizer.zig:642) dupes `lexeme` into `owned_lexeme`, a distinct allocation from the
  `digits` dupe (:645); both freed exactly once in `freeValue` (:524-526). Error paths are
  ordered with `errdefer` so an OOM between the two dupes neither leaks nor double-frees
  (the `digits_buf` errdefer + `owned_lexeme` errdefer cover every exit). Both call sites
  (in-memory :507, reader :1537) route through it, so no `token.bytes`/`number_buffer`
  alias is retained. Public API pairs `readValue`/`readValueFromReader` with the matching
  `json.freeValue` (json.zig:336). No remaining alias to `number_buffer`.

- **SEC-0023 (isMultipleOf panic-safe + CBOR float normalization).** VERIFIED.
  `isMultipleOf` short-circuits to `false` when either operand's `.digits` is not
  decimal-only (`isDecimalDigits`, number.zig:489) *before* any `(c-'0')` loop, so NaN /
  Infinity / `.`/`e` mantissas (CBOR floats and the parser's `Infinity` literal) can no
  longer underflow. `sliceAliases` (cbor.zig:201) pointer-range containment is sound:
  integers / NaN / +Inf alias `digits==lexeme`, -Inf aliases `lexeme[1..]` (inner fully
  within outer → not freed separately); finite floats get a distinct `parseNumber` digits
  buffer (parseNumber returns `.lexeme = lexeme`, fresh `.digits`) → freed once. The
  `errdefer free(lexeme)` does not fire on the success/fallback return, so no double-free
  and no leak. Containment is `@intFromPtr` arithmetic, allocator-independent (arena `free`
  is a harmless no-op; non-overlap of distinct allocations guarantees no
  misclassification; the adjacent `inner_start==outer_end` case is excluded by the
  `inner_end<=outer_end` bound).

- **SEC-0024 (widened token counters).** VERIFIED. `Token.line/col/offset` and both
  tokenizers' `line/col` are now `u64`; reader `@intCast(self.total_read)`
  (tokenizer.zig:1137) is identity-widening on 64-bit `usize`, no truncation/panic.
  Per-byte `line/col += 1` are u64. (32-bit `usize` wraps at 4 GiB inherently — outside
  the 64-bit threat model, not worsened by this change.)

- **SEC-0025 (regex total-instruction cap).** VERIFIED. `max_program_insts = 100_000` is
  enforced *inside* `Frag.concat` (regex_ecma262.zig:765) after every merge, plus a final
  guard in `compilePattern` (:583). Every fragment merge — `applyBounded`'s `min` and
  `optional` clone loops, `applyStar/Plus/Optional`, `parseConcat`, `parseAlternation` —
  funnels through `concat`, so nested-quantifier multiplication
  (`((a{1000}){1000}){1000}`) is rejected at the second nesting level with peak transient
  allocation ≈ 2× the cap. No alternative construct bypasses `concat`. `Frag.len()` is now
  a checked `std.math.cast(u32,..) orelse error.InvalidPattern` (:67), removing the bare
  `@intCast` panic.

- **SEC-0026 (streaming encoder depth bound).** VERIFIED. `writeValue` delegates to
  `writeValueDepth` (emitter.zig:190), which checks `depth > max_serialize_depth` before
  every `.arr`/`.obj` recursion. The buffered `emitValue` (:375) and size-estimator (:356)
  are likewise bounded. No unbounded public recursion entry remains in the emitter.

- **SEC-0027 (regex parser depth bound).** VERIFIED. `parseAtom` increments `self.depth`
  and rejects at `max_parse_depth = 256` *before* recursing into `parseAlternation` for
  every `(` (regex_ecma262.zig:433-435). That is the sole recursive entry of the
  recursive-descent compiler (alternation→concat→quantified→atom→alternation), so deep
  `(((…)))` returns `error.InvalidPattern` without stack overflow.

- **SEC-0028 (schema $ref fail-closed).** VERIFIED. The depth-cap branch
  (schema.zig:1075) now calls `addError(... "max $ref depth exceeded")` before returning,
  so a truncated `$ref` chain produces `ok = false`.`try` propagates OOM rather than
  swallowing it.

New cycle-2 code specifically audited for introduced defects — none found:

- Tokenizer lexeme-ownership change: no double-free/leak on any error path (above).
- CBOR `floatToNormalizedValue` + `sliceAliases`: sound across page/GPA/arena/FBA
  allocators (above).
- Regex on-stack `FixedBufferAllocator` scratch (16 KiB) + page_allocator fallback: the
  work-list reservations (`work ≤ 2n+2`, `current/next ≤ n+1`, `in_* = n`) are provable
  upper bounds — the epsilon-closure DFS pushes ≤ 2 successors per *marked* instruction
  (dedup via `in_list`), so total pushes ≤ 1+2n ≤ reservation and the lists never
  reallocate; all `pc` indices are bounds-checked (`cur_pc >= instructions.len → continue`)
  → no OOB. Fallback selection (`scratchBytes(n) <= 16 KiB`) and `scratchBytes` arithmetic
  cannot overflow (n ≤ max_program_insts). A capacity-exceed on the FBA would surface as a
  clean `error.OutOfMemory` (→ schema `catch false`), never an OOB — but the bound proof
  shows it cannot be exceeded.
- Parser JSON5 `-Infinity`/`+Infinity` (parser.zig:621): gated entirely on `opts.json5`
  (strict mode skips it; test confirms strict rejects `-Infinity`/`Infinity`/`NaN`);
  bounds-checked 8-byte compare; `-` followed by non-`Infinity` falls through to normal
  number parsing; `digits = "Infinity"` static literal is consistent with the pre-existing
  `parseJson5Literal` path and safe under the arena allocator (no per-slice free) and under
  `isMultipleOf` (SEC-0023 guard rejects it). PERF-0011 ASCII string fast-skip
  (parser.zig:548) only fast-paths `c < 0x80`; `c >= 0x80` still hits full UTF-8
  validation — behavior-preserving, no UTF-8 bypass.
- `async.zig` QUAL-0039 `lastError()`: stores a `ParseError` *value*; its `message` is
  `@errorName(err)`, a static read-only string, so the stored copy can never dangle.
- No new reachable `@intCast`/`@truncate`/`unreachable`/`catch unreachable` in production
  paths of the changed lines (the only `@bitCast` additions are test CBOR vectors; the one
  `@intCast` replaced by a checked cast is a hardening).

No findings reopened. Next available ID remains **SEC-0029** (unused).
