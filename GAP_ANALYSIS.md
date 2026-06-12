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
| GAP-0006 | CBOR tag support absent; documented `tag_datetime`/`use_definite_length`/`allow_unknown_tags` options do not exist | Medium | Partial (cycle-3: ROADMAP caveat added; runtime gap still open) |
| GAP-0007 | `diffPatch` compares numbers by lexeme → spurious `replace` ops for numerically-equal numbers | Low | Closed (cycle 1) |
| GAP-0008 | API.md signatures drift from the implementation (Tokenizer/readValue arity, AsyncIterator, CBOR options) | Low | Closed (cycle 1) |
| GAP-0009 | JSON5 `-Infinity` rejected though ROADMAP #22 lists "NaN and Infinity literals" as completed (cycle-1 example deleted it instead of fixing) | Medium | Closed (cycle 2) |
| GAP-0010 | JSON-Schema-Test-Suite is an uninitialized gitlink with no `.gitmodules`; suite tests skip (0 cases run), so GAP-0002's `pattern` suite acceptance criterion is unverified in CI | Medium | Closed (cycle 2) |
| GAP-0011 | GAP-0010 resolution docs (CHANGELOG/ROADMAP/GAP-0010 narrative) claim the suite lives at `tests/JSON-Schema-Test-Suite`, but `.gitmodules`+`suite_path` use `testdata/JSON-Schema-Test-Suite` → docs contradict the actual wiring; pin commit dropped (unreproducible fetch) | Low | Closed (cycle 3) |
| GAP-0012 | README + `build.zig.zon` advertise Zig **0.15.2**, but the library/examples are built and migrated to Zig **0.16.0** APIs → stale version claim misleads consumers | Low | Closed (cycle 3) |

---

## Deferred / Accepted by Design

The following items were evaluated during the multi-cycle audit (2026-06) and **intentionally not implemented** this round. They are tracked, justified trade-offs — **not open defects**. None is an untrusted-input memory-safety or DoS exposure (those were all closed); each is either a feature addition, an unneeded capability, a deliberate safety-over-speed choice, or a security-motivated no-op. They are recorded here as the single authoritative list of what was deferred and why.

| Item | Disposition | Rationale (short) | Cross-reference |
|------|-------------|-------------------|-----------------|
| **CBOR datetime/bignum tag round-trip** | Deferred — feature | Tag *safety* (depth limit, bounded allocation, no leak/invalid-free) is fully closed. Preserving/round-tripping tag *semantics* (datetime tag 0/1, bignum tag 2/3) is a feature, not a correctness/security bug; decode currently unwraps and **discards** the tag number. | [GAP-0006](#gap-0006-cbor-tag-support-absent-documented-options-do-not-exist) (Partial); ROADMAP #36 caveated |
| **Regex capturing-group semantics** | Deferred — not needed | The rewritten ECMA-262 engine supports alternation `\|` and grouping `()` as **non-capturing**, which is exactly what JSON Schema `pattern`/`patternProperties` require (match / no-match; no capture extraction). No public feature consumes captures. | [GAP-0002](#gap-0002-ecma-262-regex-ignores-alternation-and-groups) resolution; `src/regex_ecma262.zig` |
| **Several micro-performance items** | Deferred — low value / safety-first | Small allocation/scan overheads, several of which are the deliberate cost of memory-safety fixes (e.g. owning number lexemes), or would change the public `Value` layout, or carry correctness risk for negligible gain. Common parser/serializer hot paths were optimized (PERF-0001..0005, 0007, 0010); these residual items are not worth destabilizing hardened code. | `PERF_GAP_ANALYSIS.md`: PERF-0006, PERF-0008, PERF-0009, PERF-0011, PERF-0012, PERF-0013, PERF-0014 (all Deferred with rationale) |
| **Inert, no-network JSON-LD remote loader** | Accepted — by design (security) | Implicit network fetch of attacker-controlled `@context` / `$ref` URLs would be an SSRF primitive. The remote-context loader is intentionally inert (no network I/O); callers opt in by supplying their own allowlisting `document_loader`, or use `preloadContext` + cache-backed `loadContext`. | [GAP-0004](#gap-0004-json-ld-remote-context-loading-is-a-no-op-placeholder) (Closed by-design); `SECURITY_GAP_ANALYSIS.md` SEC-0015; `QUALITY_GAP_ANALYSIS.md` QUAL-0029 |

### Detail

- **CBOR datetime/bignum tag round-trip (feature, deferred).** The CBOR decoder safely handles tags — `decodeTagged` enforces the nesting-depth limit, definite-length containers are bounded by remaining input, and float/NaN/Infinity lexemes are heap-owned so freeing is always valid. What it does **not** do is preserve tag *meaning*: a CBOR datetime (tag 0/1) or bignum (tag 2/3) is unwrapped to its bare underlying value and the tag number is dropped, so semantics do not round-trip. The advertised `tag_datetime` / `use_definite_length` / `allow_unknown_tags` option fields do not exist on the real structs (the docs were reconciled to the actual structs under GAP-0008). Implementing tag-aware encode/decode + round-trip is a feature for a future release; it is honestly caveated in `docs/ROADMAP.md` #36. See GAP-0006.

- **Regex capturing groups (unneeded, deferred).** Cycle-1 rewrote the regex engine from a flat tokenizer (where `|`, `(`, `)` were silent no-ops that silently corrupted `pattern` validation) into a proper Pike NFA. Alternation and grouping now compile and match correctly, with bounded repetition and a global step budget. Groups are treated as **non-capturing** — capture-group *extraction* is not implemented because JSON Schema `pattern`/`patternProperties` only need a boolean match decision, and no other public feature exposes captures. Adding capture semantics is a future enhancement, not a correctness gap for the advertised surface. See GAP-0002.

- **Micro-performance items (deferred, safety-first).** The dominant parser/serializer hot paths were optimized (SIMD whitespace/string scan, no-escape string fast-path, small-object linear dedup, O(n²) leading-zero strip removed, regex scratch reuse). The remaining items in `PERF_GAP_ANALYSIS.md` are deliberately deferred: **PERF-0012/0013** (extra small allocations per CBOR float / streamed number) are the *cost* of the SEC-0022/SEC-0023 memory-safety fixes — reducing them means re-introducing lexeme/digits aliasing, the exact use-after-free hazard class just eliminated; **PERF-0009** would change the public `Value`/`Number` layout; **PERF-0011** (whitespace line/col via popcount) carries error-position correctness risk; **PERF-0006** (streaming-input prefix compaction), **PERF-0008** (SIMD find-first scalarization + the rare >u64-divisor big-int fallback's `page_allocator`), and **PERF-0014** (a short digit re-scan) are negligible for typical inputs. Each is acceptable for the value delivered and not worth destabilizing the hardened memory code.

- **Inert no-network JSON-LD remote loader (accepted by design).** `createDocumentLoader` / `staticLoader` return `null` and perform **no** network I/O. This is a security decision, not an oversight: automatically fetching attacker-controlled `@context` / external `$ref` URLs would be a server-side request forgery (SSRF) primitive. Callers that need remote contexts supply their own allowlisting `Options.document_loader`, or preload contexts into the cache (`preloadContext` + `loadContext`, which is fully owned and leak-clean). The residual `catch return null` sites in the loader (QUAL-0029) mask `OutOfMemory` only inside this inert path, whose `?Value` / `?[]const u8` callback contract cannot propagate an error without a public-API change for an inert feature — also deferred. See GAP-0004, SEC-0015, QUAL-0029.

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
- **Cycle-3 re-verification:** Still **Partial** — the core defect persists. `src/cbor.zig:1508-1517` `decodeTagged` still reads then **discards** the tag (`_ = try self.readArgument(additional); // Skip tag`) and returns the bare underlying value, so datetime/bignum semantics are lost on round-trip; the only `writeTag` call in the encoder is for `self_describe` (`src/cbor.zig:228`), never datetime/bignum. The docs half of this gap is now **resolved**: `docs/API.md:1038-1062` documents `CborEncodeOptions`/`CborDecodeOptions` as exactly `cbor.EncodeOptions` (`canonical`/`max_depth`/`minimal_encoding`/`self_describe`) and `cbor.DecodeOptions` (`max_depth`/`max_string_len`/`allow_indefinite`/`strict`) — field-for-field with source (`src/cbor.zig:149-180`); the phantom `tag_datetime`/`use_definite_length`/`allow_unknown_tags` fields no longer appear in `docs/API.md` (reconciled by GAP-0008). However `docs/ROADMAP.md:902` ("Tag support (datetime, bignum, etc.)") and `:937` ("Tags (major type 6)") **still list CBOR tag support as a Completed #36 feature without caveat**, which the discard-on-decode behavior does not satisfy — the ROADMAP claim remains overstated.
- **Cycle-3 ROADMAP caveat (docs):** The ROADMAP overstatement called out above is now corrected. `docs/ROADMAP.md` #36 status reads "Completed (core); tag handling **partial** — see caveat below (GAP-0006)", a blockquote caveat explains that tag *decoding* is partial (tags are unwrapped but the tag number is **discarded** and not round-tripped, and `tag_datetime`/`use_definite_length`/`allow_unknown_tags` do not exist), and the "Tag support" / "Tags (major type 6)" feature bullets are qualified as **partial** with a cross-reference to GAP-0006. This resolves only the docs-accuracy half of GAP-0006; the runtime gap (tag-aware encode/decode + round-trip) **remains Partial** and Open — no code change was made.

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

---

## GAP-0009: JSON5 `-Infinity` is rejected although ROADMAP advertises it (cycle-1 example dropped the feature instead of fixing the parser)

- **Severity:** Medium
- **Requirement:** ROADMAP #22 "JSON5 Support" — **Status: Completed** — lists under **Features**: *"NaN and **Infinity** literals"* (`docs/ROADMAP.md:440`, section heading `docs/ROADMAP.md:425`). JSON5 §7 (the spec the feature claims to implement) defines the number grammar as `[+-]?(Infinity|NaN|...)`, so negative infinity is a first-class JSON5 number.
- **Status:** Closed (cycle 2). Surfaced by the GAP-0005 cycle-1 remediation, which "fixed" `examples/10_json5.zig` by **deleting** the `negative_infinity: -Infinity` line rather than implementing it (`examples/10_json5.zig` diff `284b139..HEAD`: the `-Infinity` member was removed with the comment *"Negative infinity (`-Infinity`) is a JSON5 form the current parser does not yet accept, so it is omitted here"*). The example no longer demonstrates a feature the ROADMAP still claims as Completed.
- **Resolution (cycle 2):** `parseNumber` (`src/parser.zig`) now recognizes a signed `Infinity` literal in JSON5 mode immediately after consuming the leading sign. `-Infinity` yields the canonical negative-infinity `Number` (`lexeme = "-Infinity"`, `sign = -1`, `digits = "Infinity"`, `exp10 = 0`) — identical to the shape `cbor.zig` `floatToNormalizedValue` produces for `-inf`, so downstream float conversion gives `-std.math.inf(f64)`. For symmetry `+Infinity` (the engine already accepts a leading `+` in JSON5) yields the positive-infinity sentinel. Strict JSON is unchanged: `parseValue` only routes `-`/`+` to `parseNumber`, the new branch is gated on `self.opts.json5`, and a non-digit `I` in strict mode still falls through to `error.InvalidNumber` — strict mode continues to reject all of `Infinity`/`-Infinity`/`NaN`/`+Infinity`/`-NaN`. `-NaN`/`+NaN` are not part of the advertised surface and remain rejected (the unsigned `NaN` literal is unaffected, still handled by `parseJson5Literal`). Co-located tests added: `test "json5: -Infinity parses to negative infinity (GAP-0009)"`, `test "json5: +Infinity parses to positive infinity (GAP-0009)"`, `test "strict JSON rejects -Infinity / Infinity / NaN (GAP-0009)"`, `test "json5 still parses Infinity and NaN (GAP-0009 regression)"`, `test "json5: -Infinity inside array/object (GAP-0009)"`. `zig build test` (451 pass / 1 skip), `test-accept` (14/14), `test-data` (34/34) all green; `fmt-check` clean. Note: this remediation is scoped to `src/parser.zig` only; restoring the `negative_infinity: -Infinity` member in `examples/10_json5.zig` (also called out in the acceptance criteria) is left to the example owner — the parser the example exercises now accepts it. **Example restored (cycle 2, Batch H):** `examples/10_json5.zig` now includes the `negative_infinity: -Infinity` member again (with an updated comment noting the parser accepts it); `cd examples && zig build` and `zig build run-10` both succeed and the example prints `negative_infinity: -Infinity`.
- **Evidence:**
  - Parser dispatch routes a leading `-` to `parseNumber`, **not** to `parseJson5Literal`: `src/parser.zig:200` `'-' => self.parseNumber()`. `parseJson5Literal` (`src/parser.zig:225-246`) only recognizes bare `Infinity`/`NaN` (no sign), and `parseNumber` (`src/parser.zig:589-597`) consumes the `-` then only handles hex / leading-decimal / digit forms — there is no `-Infinity` branch. So after the sign is eaten, the `I` of `Infinity` falls through to `error.InvalidNumber`/`UnexpectedToken`.
  - Empirical probe (compiled against the `json` module, run via a temporary build step):

    ```text
    JSON5 -Infinity: REJECTED err=error.JsonParse
    JSON5 Infinity:  PARSED (ok)
    JSON5 NaN:       PARSED (ok)
    ```

  - Test coverage confirms the asymmetry: `src/parser.zig` has `test "json5: Infinity"` (`:1321`) and `test "json5: NaN"` (`:1328`) but **no** `-Infinity` test.
- **Why this is a gap:** The ROADMAP advertises "NaN and Infinity literals" as a *completed* JSON5 feature, and JSON5 numbers are signed; `-Infinity` is part of the advertised surface. The library parses `Infinity` and `NaN` but rejects `-Infinity`, so the claim is only partially true. The cycle-1 example edit hid the failure instead of resolving it.
- **Impact/Risk:** JSON5 documents containing `-Infinity` (a valid JSON5 number, commonly emitted by JavaScript `JSON5.stringify`) fail to parse with a generic `error.JsonParse`. Low blast radius (JSON5 opt-in, edge value) but a real correctness/claim mismatch.
- **What's needed:** Add a `-Infinity` branch — either in `parseNumber` (after consuming `-`, peek for `Infinity` and emit a number with `sign = -1`, `lexeme = "-Infinity"`), or have `parseJson5Literal` handle an optional leading sign — **or** drop "Infinity literals" → "positive Infinity literal only" from `docs/ROADMAP.md:440` and document the limitation.
- **Acceptance criteria:** `json.parse(a, "-Infinity", .{ .json5 = true }, &err)` succeeds and yields a number whose lexeme is `"-Infinity"` (sign `-1`); a co-located `test "json5: -Infinity"` asserts it; `examples/10_json5.zig` restores the `negative_infinity: -Infinity` member and still runs. (If instead the docs are corrected, the ROADMAP no longer claims `-Infinity` and the example comment references the documented limitation.)

---

## GAP-0010: JSON-Schema-Test-Suite gitlink is uninitialized (no `.gitmodules`); the suite test runs **0** cases, so GAP-0002's `pattern`-suite acceptance criterion is unverified

- **Severity:** Medium
- **Requirement:** GAP-0002's own acceptance criterion (this document) requires *"Add the JSON-Schema-Test-Suite `pattern` cases"*; `tests/schema_suite.zig` is wired as the `test-schema` build step (`build.zig:126-140`) to run the draft2020-12 suite, and README/ROADMAP advertise *"JSON Schema 2020-12 Validation — Full draft support"* (`README.md:18`, `docs/ROADMAP.md:18`). A vendored conformance suite is the evidence backing that claim.
- **Status:** Closed (cycle 2). Introduced/exposed by the cycle-1 change to `tests/schema_suite.zig` (`284b139..HEAD`) that added `suiteAvailable()` to **skip** (`error.SkipZigTest`) when the fixture directory is absent — a reasonable guard, but it converts a hard failure into a silent no-op given the suite is not actually present.
- **Resolution (cycle 2):** Three-part fix, all within the test/docs surface (no `src/` change):
  1. **Path reconciled to one canonical location.** `suite_path` in `tests/schema_suite.zig` points at `testdata/JSON-Schema-Test-Suite/tests/draft2020-12/` (matching the declared submodule path), so a future `git submodule update --init` lands fixtures exactly where the runner reads them. The graceful skip is preserved: `suiteAvailable()` still returns `false` when the dir is absent and every file-driven `runTestFile` returns `error.SkipZigTest` rather than failing — `zig build test-schema` stays exit 0 (verified: 17 pass / 37 skip). *(GAP-0011, cycle 3: this narrative originally said `tests/JSON-Schema-Test-Suite`; corrected to the actual `testdata/` path the code and `.gitmodules` use.)*
  2. **Submodule wired.** Added a repo-root `.gitmodules` declaring `testdata/JSON-Schema-Test-Suite` → `https://github.com/json-schema-org/JSON-Schema-Test-Suite.git` (branch `main`, shallow), so the conformance fixtures are fetchable on demand via `git submodule update --init` (not run here — no network). The full file-driven suite then executes in addition to the inline floor.
  3. **Inline conformance floor added.** `tests/schema_suite.zig` now ships 16 fixture-INDEPENDENT `test` blocks that run under `zig build test-schema` regardless of whether the vendored suite is present, validating against the public `json.parse`→`json.compileSchema`→`json.validate` API (leak-clean via `ValidationReport.deinit`). They cover `type`, `required`, `properties`, `enum`, `const`, `minimum`/`maximum`/`exclusiveMinimum`, `multipleOf`, `items`, `anyOf`/`oneOf`/`not`, and `$ref`, plus heavy emphasis on the GAP-0002 regression area — ECMA-262 `pattern`/`patternProperties` with alternation `|` and groups `()`: `^(cat|dog)$`, unanchored `cat|dog`, `^(a|b)(c|d)$`, `^(ab)+$` (group quantifier whole-group), `^(a|b|c){2,3}$`, and `patternProperties` `^(id|ref)$`. ~70 individual assertions across the 16 tests; all pass (so GAP-0002's closure is now backed by executed conformance evidence in this checkout, not just a manual probe). Documented in `docs/ROADMAP.md` (new "Conformance Testing" section) and `CHANGELOG.md`: full official-suite conformance is optional via `git submodule update --init`, with the inline floor as the always-on baseline.
  - **Note:** the canonical, `.gitmodules`-mapped, runner-read location is `testdata/JSON-Schema-Test-Suite`; code (`suite_path`) and `.gitmodules` agree on this path. *(GAP-0011, cycle 3: this note previously claimed the canonical location was `tests/JSON-Schema-Test-Suite`, contradicting the committed wiring; corrected to `testdata/`.)*
- **Evidence:**
  - `testdata/JSON-Schema-Test-Suite` is a git **gitlink** (submodule commit pointer), not a populated tree: `git ls-tree HEAD testdata/JSON-Schema-Test-Suite` → `160000 commit 910af732e8cd8ff294887ce41fdb16d710f62907`.
  - There is **no `.gitmodules`** file (`cat .gitmodules` → No such file or directory), so `git submodule update --init` has no mapping and cannot fetch it: `git submodule status` → `fatal: no submodule mapping found in .gitmodules for path 'testdata/JSON-Schema-Test-Suite'`.
  - The working-tree directory is empty — `find testdata/JSON-Schema-Test-Suite -name '*.json'` returns nothing; `testdata/JSON-Schema-Test-Suite/tests/draft2020-12/` (the path `suite_path` in `tests/schema_suite.zig:8` points at) does not exist.
  - Running the step proves the suite is inert:

    ```text
    $ zig build test-schema
    JSON-Schema-Test-Suite fixtures not found at 'testdata/JSON-Schema-Test-Suite/tests/draft2020-12/'; skipping suite tests.
    JSON Schema Test Suite Results:
      Total: 0   Passed: 0   Failed: 0   Skipped: 0
    ```

  - `tests/schema_suite.zig:60-79` — `suiteAvailable()` returns `false` → every `runTestFile` returns `error.SkipZigTest`, so 0 conformance cases execute.
- **Why this is a gap:** The schema conformance suite — including the `pattern` cases that GAP-0002's acceptance criterion calls for — never runs in this checkout or in CI (the submodule cannot be initialized without a `.gitmodules` mapping). The regex-alternation closure (GAP-0002) is verified only by the small co-located engine tests and a manual probe, **not** by the official suite it claims. "Full draft support" is asserted without executable conformance evidence here.
- **Impact/Risk:** Regressions in schema validation (including regex `pattern`/`patternProperties`) are invisible to the only suite-level gate. Anyone cloning the repo gets an empty fixtures dir and a green-but-empty `test-schema`. Medium: correctness-evidence gap, not a runtime bug.
- **What's needed:** Either (a) commit a `.gitmodules` mapping `testdata/JSON-Schema-Test-Suite` → the upstream JSON-Schema-Org/JSON-Schema-Test-Suite repo at commit `910af732…` and document `git submodule update --init` (and wire it in CI), or (b) vendor the needed `draft2020-12/*.json` fixtures (at least `pattern.json`, `patternProperties.json`) directly into `testdata/`, or (c) if neither, downgrade the README/ROADMAP "Full draft support" claim to reflect that only the bundled subset is verified. The skip should additionally **fail** (not silently pass) in CI when fixtures are expected.
- **Acceptance criteria:** `zig build test-schema` runs a non-zero number of suite cases (`Total > 0`) on a fresh clone after the documented init step, the draft2020-12 `pattern` cases are among them, and CI fails if the suite is unexpectedly empty. GAP-0002's "Add the JSON-Schema-Test-Suite pattern cases" criterion is then backed by executed tests.

---

## GAP-0011: GAP-0010 resolution docs claim a `tests/` suite path that contradicts the actual `testdata/` wiring; submodule pin dropped

- **Severity:** Low
- **Category:** Docs
- **Status:** Closed (cycle 3). Introduced by the GAP-0010 (cycle-2) remediation, whose written resolution describes a path reconciliation that the committed code did **not** perform.
- **Resolution (cycle 3):** Reconciled every doc reference to the actual `testdata/JSON-Schema-Test-Suite` path that `suite_path` (`tests/schema_suite.zig:17`) and `.gitmodules` already use. Corrected: `tests/schema_suite.zig:426` header comment, `CHANGELOG.md` (suite-path lines), `docs/ROADMAP.md` Conformance-Testing section, and the GAP-0010 resolution narrative + note in this document (lines 297, 300, now reading `testdata/`). The historical wrong paths quoted inside this GAP-0011 finding (lines 331/334) are retained verbatim because they document the contradiction being fixed. The submodule-pin re-add (`910af732…`) and CI empty-suite gate are out of the docs-only owned surface here and remain open improvements noted under the acceptance criteria; the path/wiring contradiction (the substance of GAP-0011) is resolved. Docs + code + `.gitmodules` now agree on `testdata/`.
- **Requirement source:** GAP-0010 (this document) closure narrative; `CHANGELOG.md` Unreleased; `docs/ROADMAP.md` "Conformance Testing".
- **Current state (evidence):**
  - The runner reads `testdata/`: `tests/schema_suite.zig:17` → `const suite_path = "testdata/JSON-Schema-Test-Suite/tests/draft2020-12/";` and the file header comment `tests/schema_suite.zig:9` says the submodule is at `testdata/JSON-Schema-Test-Suite`.
  - `.gitmodules:2` → `path = testdata/JSON-Schema-Test-Suite` (so code + gitmodules agree: `testdata/`, and the fetch-on-demand path is functional).
  - But the closure docs claim `tests/`: `GAP_ANALYSIS.md:294` ("`suite_path` … now points at `tests/JSON-Schema-Test-Suite/tests/draft2020-12/`"), `GAP_ANALYSIS.md:295,297` ("Added a repo-root `.gitmodules` declaring `tests/JSON-Schema-Test-Suite` …", "the canonical … location is now `tests/JSON-Schema-Test-Suite`"), `CHANGELOG.md:19,25`, `docs/ROADMAP.md:76`, and `tests/schema_suite.zig:426`. None of these match the committed `testdata/` wiring.
  - `git ls-tree HEAD | grep 160000` returns nothing — the prior `testdata/JSON-Schema-Test-Suite` gitlink at commit `910af732…` is no longer recorded, so `git submodule update --init` would fetch the un-pinned `main` HEAD (GAP-0010's acceptance criterion and its own "What's needed (a)" asked the mapping to pin commit `910af732…`).
  - Observed: `zig build test-schema --summary all` → `17/54 tests passed (37 skipped)`, exit 0; banner prints `…fixtures not found at 'testdata/JSON-Schema-Test-Suite/tests/draft2020-12/'` (confirms the live path is `testdata/`, not `tests/`).
- **Why this is a gap:** The closure record asserts a path/wiring (`tests/JSON-Schema-Test-Suite`, pinned commit) that is not in the tree. A reader following the docs to verify or to wire CI will look in the wrong place. The GAP-0010 *functional* intent (inline floor runs unconditionally, file-driven suite skips gracefully, submodule fetchable) is met at `testdata/`, so this is documentation/repro accuracy, not a runtime defect.
- **Impact/Risk:** Low. Confusion for contributors/CI authors; unpinned submodule fetch is non-reproducible (upstream `main` drift). No effect on the always-on inline floor.
- **Recommended fix:** Pick one canonical path and make docs + code + `.gitmodules` agree (simplest: keep `testdata/`, and correct `GAP_ANALYSIS.md:294-297`, `CHANGELOG.md:19,25`, `docs/ROADMAP.md:76`, `tests/schema_suite.zig:426` to say `testdata/`). Re-add the submodule commit pin (`910af732…` or a deliberate newer SHA) so `git submodule update --init` is reproducible. Optionally wire a CI job that fails when fixtures are expected but `Total == 0`.
- **Acceptance criteria:** Every doc reference to the suite path matches `suite_path`/`.gitmodules` exactly; `git config -f .gitmodules` and `git ls-tree HEAD` show a pinned commit for the suite path; a fresh `git submodule update --init` populates the path the runner reads and `zig build test-schema` reports `Total > 0`.

---

## GAP-0012: README and `build.zig.zon` advertise Zig 0.15.2 while the library targets Zig 0.16.0

- **Severity:** Low
- **Category:** Docs
- **Status:** Closed (cycle 3). Pre-existing, surfaced this cycle: the toolchain in use is Zig 0.16.0 and the cycle-1/2 remediations explicitly migrated example and library code to Zig 0.16 APIs (e.g. `std.heap.DebugAllocator`, `std.Io.*`, `std.Io.Writer.Allocating`), but the advertised version was never updated.
- **Resolution (cycle 3):** Updated `README.md:3` ("…for Zig 0.16.0…") and the `README.md` status table ("Zig Version | 0.16.0+"), and set `build.zig.zon` `.minimum_zig_version = "0.16.0"` to match the 0.16-only APIs the code requires. Verified `zig build` and the full gate pass under Zig 0.16.0 after the manifest edit.
- **Requirement source:** `README.md:3,12` (version claim); `build.zig.zon:4` (`minimum_zig_version`); GAP-0005 resolution text ("brought up to the current Zig 0.16 + library API").
- **Current state (evidence):**
  - `README.md:3` "A fully RFC 8259 compliant JSON library for Zig **0.15.2** …"; `README.md:12` table "Zig Version | **0.15.2+**".
  - `build.zig.zon:4` → `.minimum_zig_version = "0.15.2"`.
  - Actual toolchain: `zig version` → `0.16.0`; the build, all 4 test steps (`zig build test` 451/452, `test-schema` 17/54), and `cd examples && zig build` (10 exes) succeed under 0.16.0.
  - The code uses 0.16-only APIs throughout (`tests/schema_suite.zig:60` `std.Io.Threaded.global_single_threaded.io()`, examples use `std.heap.DebugAllocator` / `std.Io.Writer.Allocating`), which do not exist under 0.15.2 — so the advertised minimum is not merely conservative, it is wrong.
- **Why this is a gap:** README/manifest advertise a Zig version the code will not compile under. A consumer on 0.15.2 following the README will hit build failures; the `minimum_zig_version` gate will not protect them because it is set too low.
- **Impact/Risk:** Low. Onboarding friction and a false compatibility claim; no runtime defect.
- **Recommended fix:** Update `README.md:3,12` and `build.zig.zon:4` to `0.16.0` (and the badge/text accordingly). Confirm the minimum against a clean 0.16.0 build.
- **Acceptance criteria:** `README.md` and `build.zig.zon` state Zig `0.16.0` (or the verified minimum), and that version is the one under which `zig build test-all` passes.
