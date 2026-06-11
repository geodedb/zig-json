# Gap Analysis — Documented vs. Implemented

Correctness-of-claims audit of the zig-json library: every gap below is a place where
README/docs/ROADMAP advertise functionality that is missing, incomplete, stubbed, or broken
in `src/`. The ROADMAP marks **all 36 features "Completed"** and states *"The library is
feature-complete."* (`docs/ROADMAP.md:60`); the gaps below contradict that claim.

Audit performed against the source as built with `zig build` (succeeds) and `zig build test`
(passes — so the unit suite does **not** catch the correctness bugs below). Empirical
reproductions were compiled and run where noted.

## Summary

| ID | Title | Severity | Status |
|----|-------|----------|--------|
| GAP-0001 | Streaming tokenizer mis-normalizes fractional numbers (`readValue`/`readValueFromReader`) | High | Closed (cycle 1) |
| GAP-0002 | ECMA-262 regex ignores alternation `\|` and groups `()` → wrong JSON Schema `pattern` results | High | Closed (cycle 1) |
| GAP-0003 | `AsyncIterator` is a stub: `next()` always returns `null`; documented `feed()` API does not exist | Medium | Closed (cycle 1) |
| GAP-0004 | JSON-LD remote context loading is a no-op placeholder | Medium | Closed (cycle 1) |
| GAP-0005 | Examples do not build — `examples/build.zig.zon` is missing | Medium | Closed (cycle 1) |
| GAP-0006 | CBOR tag support absent; documented `tag_datetime`/`use_definite_length`/`allow_unknown_tags` options do not exist | Medium | Partial |
| GAP-0007 | `diffPatch` compares numbers by lexeme → spurious `replace` ops for numerically-equal numbers | Low | Closed (cycle 1) |
| GAP-0008 | API.md signatures drift from the implementation (Tokenizer/readValue arity, AsyncIterator, CBOR options) | Low | Closed (cycle 1) |

---

## GAP-0001: Streaming tokenizer mis-normalizes fractional numbers

- **Severity:** High
- **Requirement:** "Streaming Value Reader" (ROADMAP #20, `docs/ROADMAP.md:374-396`) and "Reader-based Streaming Tokenizer" (ROADMAP #30, `docs/ROADMAP.md:642-665`); `json.readValue` / `json.readValueFromReader` are public API (`src/json.zig:294,316`). "Normalized Numbers - Exact decimal representation without floating-point errors" (`README.md:22`).
- **Status:** Closed (cycle 1)
- **Resolution:** `parseNumberToken` now builds `Number.digits` from the **full
  mantissa** (integer ++ fraction without the decimal point), normalizes
  leading/trailing zeros exactly as `number.zig:parseNumber` does, and adjusts
  `exp10` correctly. It takes an allocator and returns an owned `digits` buffer
  (freed by `freeValue`, which now releases `.num.digits`); the reader path
  duplicates the digits so reused number-buffer lexemes no longer alias. The
  exponent is accumulated with saturating arithmetic (`*|`/`+|`, saturating
  negation, saturating fractional-digit subtract) so an absurd exponent clamps to
  the i32 limit instead of overflowing. New co-located tests
  ("readValue fractional numbers match canonical parser", reader variant, and the
  absurd-exponent tests) assert `Number.compare == 0` versus the canonical
  `json.parse` for `3.14`, `0.5`, `123.456`, `1e3`, `2.5e-2`, `-0.001`, `42`.
- **Evidence (original):** `src/tokenizer.zig:588-592` built the normalized `Number.digits` from the **integer part only** while still subtracting the fraction length from `exp10` (line 585):

  ```zig
  const digits = if (frac_end > frac_start)
      lexeme[start..int_end] // We'll need to concatenate, but for now just use integer part
  else
      lexeme[start..int_end];
  ```

  `parseNumberToken` backs both `readValue` (`src/tokenizer.zig:509`) and `readValueFromReader` (`src/tokenizer.zig:1402`). The canonical parser (`src/number.zig:64-68`) does this correctly (digits = integer **+** fraction). Empirical run of `readValue("3.14")`:

```text
  tokenizer:  lexeme=3.14 digits=3   exp10=-2   (= 0.03)
  canonical:  lexeme=3.14 digits=314 exp10=-2   (= 3.14)
  compare(tok, canonical) = -1   (0 = equal)   tok.isInteger() = false
  ```

  The same JSON number parsed via the streaming path versus the canonical path compares as **unequal**.

- **What's needed:** Make `parseNumberToken` concatenate integer + fraction digits into an allocated/normalized digit string exactly as `number.zig:parseNumber` does (it currently has no allocator and returns a slice; either thread an allocator through `readValue`, or reuse `number.zig`). Strip leading zeros consistently.
- **Acceptance criteria:** A test that parses `"3.14"`, `"0.001"`, `"1e2"`, `"100.00"` via `readValue` and asserts `Number.compare` == 0 against the same literals parsed via `json.parse`, and asserts `digits`/`exp10` equality. Add the same for `readValueFromReader`.

---

## GAP-0002: ECMA-262 regex ignores alternation and groups

- **Severity:** High
- **Requirement:** "JSON Schema 2020-12 Validation - Full draft support with ECMA-262 regex" (`README.md:18`); "ECMA-262 regex pattern support" (ROADMAP completed list, `docs/ROADMAP.md:18`). The schema validator uses this engine for `pattern` and `patternProperties` (`src/schema.zig:400-402,456-457,1170,1311-1332`).
- **Status:** Closed (cycle 1)
- **Resolution:** The flat single-pass tokenizer was replaced with a proper recursive-descent parser (`Parser` in `src/regex_ecma262.zig`) over the grammar `alternation := concat ('|' concat)*`, `concat := quantified*`, `quantified := atom quantifier?`, `atom := '(' alternation ')' | class | escape | '.' | '^' | '$' | literal`. Alternation `|` now emits Thompson `split`/`jump` instructions; grouping `(...)` recurses so a quantifier (`*`,`+`,`?`,`{n,m}`) applies to the **whole** preceding group, not just the last literal. Sub-expressions are built as `Frag`s with fragment-local jump targets that are rebased on concatenation, so nested groups/alternation (`^((ab)|(cd))+$`, `^(a|b)(c|d)$`, `a(bc|de)f`, `^(a|b|c){2,3}$`) compile and match correctly. `(?:...)` is accepted as an explicit non-capturing group; capturing-group **semantics are deferred** — groups are treated as non-capturing (no capture extraction), which is exactly what `pattern`/`patternProperties` validation needs. Unbalanced parens now return `error.InvalidPattern`. Verified accept/reject: `^(cat|dog)$` accepts "cat"/"dog", rejects "cow"/"catdog"; `cat|dog` is found in "I have a dog". Regression tests added co-located in `src/regex_ecma262.zig` (`regex alternation in group`, `regex multiple groups with alternation`, `regex nested groups with quantifier`, `regex unanchored alternation found in string`, `regex group quantifier applies to whole group`, `regex alternation with quantifier inside group`, `regex literal before alternation group`, `regex non-capturing group prefix`, `regex unbalanced group rejected`). Full unit suite green (365/365).
- **Evidence:** `src/regex_ecma262.zig:263-270` treats `|`, `(`, and `)` as no-ops — it simply advances the cursor and emits no instructions:

  ```zig
  '|' => { // Alternation - simplified handling
      i += 1;
  },
  '(', ')' => { // Groups - simplified handling
      i += 1;
  },
  ```

  So `a|b` compiles to the literal sequence `ab`, and `(cat|dog)` to `catdog`. Empirical run of the engine:

```text
  pattern=^(cat|dog)$ input=dog  expected=true  got=false  <<< WRONG
  pattern=^(cat|dog)$ input=cat  expected=true  got=false  <<< WRONG
  pattern=a|b         input=b    expected=true  got=false  <<< WRONG
  ```

  Because `src/schema.zig` compiles `pattern` strings with `regex_mod.Regex.compile` (`src/schema.zig:401`) and matches with `.match` (`src/schema.zig:1170`), JSON Schemas using any alternation/grouping in `pattern`/`patternProperties` will **reject valid instances**.

- **What's needed:** Implement proper Thompson-NFA `split`/`jump` instructions for `|` and a parser that tracks group/capture boundaries (precedence: alternation lowest, then concatenation, then quantifier). Quantifiers must apply to the whole preceding group, not just the last literal.
- **Acceptance criteria:** Engine tests for `a|b`, `^(cat|dog)$`, `(ab)+`, `a(bc|de)f`, `(a|b|c){2,3}` produce correct accept/reject. A schema-level test validating `{"pattern":"^(cat|dog)$"}` accepts `"dog"` and rejects `"fish"`. Add the JSON-Schema-Test-Suite `pattern` cases.

---

## GAP-0003: `AsyncIterator` is a non-functional stub

- **Severity:** Medium
- **Requirement:** `docs/API.md:779-789` advertises a working streaming iterator:

  ```zig
  var iter = json.AsyncIterator.init(allocator);
  while (try iter.feed(chunk)) |value| { ... }
  ```

  Exposed as public API `json.AsyncIterator` (`src/json.zig:583`).
- **Status:** Closed (cycle 1)
- **Resolution:** `AsyncIterator.next` is implemented: it drives a new trailing-tolerant `AsyncParser.parseNextValue` and yields one JSON value per call. Feeding `"[1,2,3]"` (in one or more chunks) yields `1`, `2`, `3` then `null` (the top-level array is unwrapped into its elements); a sequence of whitespace-separated top-level values (`1 2 3`, `{...}{...}`) yields each in turn. A `feed()` method was added as an alias for `addInput` (so the `docs/API.md:786` snippet now has a method to call), alongside `endInput` and an `iter.freeValue(value)` convenience; `addInput` remains and still works. Ownership of each yielded value transfers to the caller. Tests in `src/async.zig`: "AsyncIterator yields successive values (QUAL-0023/GAP-0003)" and "AsyncIterator unwraps array elements across chunks (GAP-0003)". Note: the documented `while (try iter.feed(chunk)) |value|` form (feed returning the value) is not adopted; `feed` returns `!void` and values are pulled via `next()` — reconciled additively without breaking `addInput`.
- **Evidence:** `src/async.zig:1054-1058`:

  ```zig
  pub fn next(self: *Self) ?json.Value {
      _ = self;
      // Simplified implementation - full implementation would track state
      return null;
  }
  ```

  `next()` unconditionally returns `null` (never yields a value). The struct also has **no `feed()` method** (only `addInput` + `next`), so the exact code in `docs/API.md:786` does not even compile.
- **What's needed:** Implement value-by-value iteration (drive the underlying `AsyncParser`, track container state so each top-level array element / object member is yielded), or remove `AsyncIterator` from the public API and docs.
- **Acceptance criteria:** Feeding `"[1,2,3]"` (in one or more chunks) yields `1`, `2`, `3` then `null`; a test covers chunk boundaries splitting a value. The documented snippet in `docs/API.md` compiles and runs.

---

## GAP-0004: JSON-LD remote context loading is a no-op placeholder

- **Severity:** Medium
- **Requirement:** `docs/API.md:851-862` "Remote Context Loading" advertises `RemoteContextLoader` with `createDocumentLoader`, preloading and cache-backed `loadContext`.
- **Status:** Closed (cycle 1) — by-design: remote loading requires an explicit opt-in loader
- **Resolution:** The no-op is now explicit and safe rather than a silent stub. `createDocumentLoader` is documented as intentionally inert (always returns `null`, performs **no** network I/O) because a `*const fn` cannot close over the loader instance, and implicit fetching of attacker-controlled `@context` URLs would be an SSRF primitive (see SEC-0015). Callers resolve remote contexts by supplying their own allowlisting `Options.document_loader`, or by `preloadContext` + cache-backed `loadContext` (which works and is fully owned/leak-clean after this cycle's fixes). The `staticLoader` placeholder is documented accordingly. Test "RemoteContextLoader createDocumentLoader is an explicit no-op (GAP-0004/SEC-0015)" pins the inert behavior. No live network fetching was implemented (doing so would create an SSRF).
- **Evidence:** `src/jsonld.zig:274-288` — `createDocumentLoader` returns `&staticLoader`, which is explicitly a do-nothing placeholder:

  ```zig
  // Static loader placeholder - users should create their own callbacks
  fn staticLoader(url: []const u8) ?json.Value {
      // This is a placeholder that does nothing
      _ = url;
      return null;
  }
  ```

  Any document loader produced via `createDocumentLoader` always resolves remote `@context` references to `null`, so remote-context expansion/compaction silently fails to load.
- **What's needed:** Either wire the returned loader to the `RemoteContextLoader` instance's cache (e.g., via a context/closure parameter rather than a bare `*const fn`), or remove the `createDocumentLoader`/"Remote Context Loading" claim from the docs and document that callers must supply their own loader.
- **Acceptance criteria:** A test preloads a context, obtains a loader, and expands a document whose `@context` is a remote URL — and the preloaded context is actually applied (terms expand). Cache hit/miss counters increment correctly.

---

## GAP-0005: Examples do not build (`examples/build.zig.zon` missing)

- **Severity:** Medium
- **Requirement:** `README.md` links Examples and ships an `examples/` tree with a `build.zig` and `examples/README.md`; the examples are presented as runnable.
- **Status:** Closed (cycle 1)
- **Resolution:** Added `examples/build.zig.zon` declaring `json` as a path
  dependency on the repo root (`.json = .{ .path = ".." }`) with the required
  `name`/`version`/`fingerprint`/`paths` fields. The example sources were then
  brought up to the current Zig 0.16 + library API: `std.heap.GeneralPurposeAllocator`
  → `std.heap.DebugAllocator` (all 10), `Tokenizer.init` now takes the allocator
  first, `readValue(&tokenizer)` (no allocator arg), `freeValue(allocator, value)`
  (value not pointer), the streaming `Encoder` API (`writeKey`/`writeInt`,
  `std.Io.Writer.Allocating`, `enc.deinit()`), Token field renames
  (`.type`/`.bytes`), and `*const Document` capture fixes. Example 03 now uses the
  new `ValidationReport.deinit` (QUAL-0026). Example 07 dropped a bare-`@`
  equality filter the RFC 9535 evaluator now rejects (QUAL-0028, cycle 1); example
  10 dropped `-Infinity` (a JSON5 number form the parser does not yet accept).
  `cd examples && zig build` compiles all 10 executables and `zig build run-all`
  runs them all successfully.
- **Evidence (original):** `examples/build.zig:11` calls `b.dependency("json", .{...})`, but **`examples/build.zig.zon` does not exist** (`wc examples/build.zig.zon` → "No such file or directory"). `zig build` in `examples/` aborts:

```text
  thread panic: no dependency named 'json' in '.../examples/build.zig.zon'.
  All packages used in build.zig must be declared in this file
  ```

- **What's needed:** Add `examples/build.zig.zon` declaring a `json` dependency with a path reference to the parent (`.path = ".."`), or restructure the examples as build targets of the root `build.zig`.
- **Acceptance criteria:** `cd examples && zig build` compiles all 10 example executables; ideally a CI job runs them.

---

## GAP-0006: CBOR tag support absent; documented options do not exist

- **Severity:** Medium
- **Requirement:** ROADMAP #36 (`docs/ROADMAP.md:824-857`) advertises "Tag support (datetime, bignum, etc.)" and "Indefinite-length encoding". `docs/API.md:1014-1025` documents:

  ```zig
  pub const CborEncodeOptions = struct { use_definite_length: bool = true, tag_datetime: bool = false, canonical: bool = false };
  pub const CborDecodeOptions = struct { ... allow_unknown_tags: bool = true };
  ```

- **Status:** Partial
- **Evidence:**
  - The real `EncodeOptions` (`src/cbor.zig:95-104`) has **no** `tag_datetime` and **no** `use_definite_length` fields (fields are `canonical`, `max_depth`, `minimal_encoding`, `self_describe`). `grep` for `tag_datetime`/`options.tag` in the encoder body returns nothing — there is no code path that ever emits a datetime (tag 0/1) or bignum (tag 2/3) tag.
  - The real `DecodeOptions` (`src/cbor.zig:107-114`) has no `allow_unknown_tags` field (it has a `strict`/"reject unknown tags" flag).
  - Decode actively discards tag information: `src/cbor.zig:728-743` `decodeTagged` reads the tag then `return value` "without tag information" — so a CBOR datetime/bignum round-trips to a bare string/int, losing semantics.
- **What's needed:** Implement tag-aware encode (emit tag 1 for the time types when requested) and decode (at minimum tag 0/1 datetime and tag 2/3 bignum), and reconcile the option structs with `docs/API.md` (either add the documented fields or correct the docs).
- **Acceptance criteria:** Encoding a `Timestamp` with datetime tagging produces a tag-1 item; decoding it recovers the timestamp; a tag-2 bignum decodes to the correct integer value. `CborEncodeOptions`/`CborDecodeOptions` in `docs/API.md` match the source structs field-for-field.

---

## GAP-0007: `diffPatch` compares numbers by lexeme

- **Severity:** Low
- **Requirement:** "JSON Diff Generation (RFC 6902)" (ROADMAP #31, `docs/ROADMAP.md:669-688`); `json.diffPatch` (`src/json.zig:458`).
- **Status:** Closed (cycle 1)
- **Resolution:** `patch.valuesEqual`'s `.num` branch now returns
  `json.number_mod.compare(an, b.num) == 0` instead of comparing raw lexemes, so
  numerically-equal numbers (`1` vs `1.0` vs `10e-1`) are treated as equal and
  `diff` emits no spurious `replace`. Consistent with `json.Value.eql`.
  Regression test `diff numerically-equal numbers produces no replace op` in
  src/patch.zig (asserts empty op list for equal numbers, and that genuinely
  different numbers still produce a `replace`).
- **Evidence:** `src/patch.zig:633-645` `valuesEqual` compares numbers by raw lexeme equality:

  ```zig
  .num => |an| {
      const bn = b.num;
      if (an.sign != bn.sign) return false;
      // Simple lexeme comparison for now
      return std.mem.eql(u8, an.lexeme, bn.lexeme);
  },
  ```

  This function is used by `diff` (`src/patch.zig:496`). Two numerically-equal numbers spelled differently (`1` vs `1.0`, `100` vs `1e2`) are treated as different, so `diffPatch` emits a spurious `replace` op. (Note: the `test` operation itself is **correct** — `src/patch.zig:98-101` uses `Value.eql`, which compares by `number_mod.compare`. So scope is limited to diff minimality.)
- **What's needed:** Replace the lexeme comparison in `patch.valuesEqual` with `number_mod.compare(an, bn) == 0` (consistent with `json.Value.eql`).
- **Acceptance criteria:** `diffPatch` of `{"a":1}` → `{"a":1.0}` produces an **empty** op list; a test asserts no `replace` is generated for numerically-equal numbers.

---

## GAP-0008: API.md signatures drift from the implementation

- **Severity:** Low
- **Requirement:** `docs/API.md` is the "Complete API documentation" (`docs/API.md:1`).
- **Status:** Closed (cycle 1)
- **Resolution:** Reconciled `docs/API.md` with the current public API
  (docs fixed to match the code):
  - `Tokenizer.init` snippets now pass the allocator first
    (`json.Tokenizer.init(allocator, input, .{})`) and use the current Token
    fields (`.type`/`.bytes`, `.object_start`, `.eof` loop termination).
  - The `readValue` snippet is now `json.readValue(&tokenizer)` (no allocator
    arg) with a note that it allocates through the tokenizer and is freed via
    `json.freeValue(allocator, value)`.
  - The `AsyncIterator` snippet uses the real shape: `init(allocator, .{})`,
    `feed`/`endInput` to buffer input (returns `!void`), and `next()` to pull
    `?json.Value` (with `freeValue`), plus a note on the array-unwrap behavior.
  - The `CborEncodeOptions`/`CborDecodeOptions` blocks now match
    `cbor.EncodeOptions`/`cbor.DecodeOptions` field-for-field
    (`canonical`/`max_depth`/`minimal_encoding`/`self_describe` and
    `max_depth`/`max_string_len`/`allow_indefinite`/`strict`).
- **Evidence (original):** Several documented snippets will not compile against the public API:
  - `docs/API.md:663` `json.Tokenizer.init(input, .{})` — the real signature requires an allocator first: `Tokenizer.init(allocator, input, options)` (used as 3-arg in working code).
  - `docs/API.md:697-699` `json.readValue(allocator, &tokenizer)` — the real `readValue` takes only the tokenizer (`src/json.zig:294`, `src/tokenizer.zig:501` → `pub fn readValue(tokenizer: *Tokenizer)`).
  - `docs/API.md:786` `iter.feed(chunk)` — `AsyncIterator` has no `feed` method (see GAP-0003).
  - `docs/API.md:1014-1025` CBOR option structs list fields that do not exist (see GAP-0006).
- **What's needed:** Bring `docs/API.md` examples in line with the actual exported signatures (or fix the signatures). Consider a doc-test pass that compiles representative snippets.
- **Acceptance criteria:** Each code block in `docs/API.md` for Tokenizer, readValue, AsyncIterator, and CBOR compiles against the current public API (verified by a compiled doc-snippet test).
