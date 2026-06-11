# Audit Remediation Implementation Plan (Cycle 1)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close every actionable finding from the Cycle-1 audit (SECURITY_GAP_ANALYSIS.md, QUALITY_GAP_ANALYSIS.md, PERF_GAP_ANALYSIS.md, GAP_ANALYSIS.md, APPSEC_REVIEW.md) with minimal, correct, test-backed fixes, keeping `zig build` and `zig build test-all` green.

**Architecture:** Each task owns a disjoint set of source files so fixes never collide. Tasks run **sequentially** (Zig shares one `.zig-cache`/`zig-out`; parallel in-place builds corrupt it). Each task is test-driven: write a reproduction test that FAILS on the current bug, implement the minimal fix, confirm the test PASSES and the full suite stays green, then mark the finding `Closed` in its tracking doc.

**Tech Stack:** Zig 0.16.0; build via `zig build`; tests via `zig build test`, `zig build test-accept`, `zig build test-data`, `zig build test-schema` (umbrella `zig build test-all`); format gate `zig build fmt-check`.

**Threat model:** This is a parser/serializer library — primary threat is **untrusted input**. The worst findings are remotely-triggerable memory corruption (invalid free / UAF / double-free) and DoS (unbounded recursion → stack overflow; attacker-controlled allocation → OOM; quadratic blowups). Memory-corruption fixes take priority over DoS, which take priority over correctness, which take priority over performance, which take priority over hygiene/docs.

**Shared-file rules for every implementing subagent:**

- Edit ONLY the files your task owns (listed under **Files**). If you believe another file must change, STOP and report it — do not edit it.
- Do NOT edit `src/json.zig` (the umbrella re-export). If a new public symbol must be exported, report it back; the orchestrator will handle umbrella wiring in a dedicated step.
- Add reproduction tests as `test "..." { ... }` blocks INSIDE the file you own (Zig co-locates unit tests), unless the file already routes tests elsewhere. This avoids test-file collisions between tasks.
- Before returning: run `zig build` then `zig build test-all` from the repo root and paste the tail. Run `zig build fmt-check`; if it flags your file, run `zig fmt` on it.
- After a finding is verified fixed, edit its tracking doc: change that finding's `**Status:** Open` → `**Status:** Closed (cycle 1)` and add a one-line `**Resolution:**` note with the commit-worthy summary. Do not delete entries.
- Keep fixes MINIMAL and backwards-compatible. Prefer returning a proper `error.X` over panicking. Introduce explicit limits (depth, length, quantifier) as named constants with sane defaults; make them configurable via existing options structs where one already exists.

---

## Priority 0 — Memory corruption (Critical, untrusted-input-triggerable)

### Task 1: CBOR decode/encode memory & DoS safety

**Files:**

- Modify: `src/cbor.zig`
- Test: co-located `test` blocks in `src/cbor.zig`

**Findings to close:** SEC-0001 (tag recursion bypasses depth → stack overflow), SEC-0006 (eager alloc from unvalidated length), SEC-0009 (definite-length array/map leaks decoded children on error), QUAL-0001 (NaN/Infinity decodes to static lexeme that `free` then frees → invalid free), QUAL-0007 (`decodeTagged` no depth tracking — same root as SEC-0001), QUAL-0008 (definite array/map allocate attacker length before bounds check — same root as SEC-0006), QUAL-0019 (encoder negation of `i64` minimum overflows → panic), and the CBOR portion of QUAL-0016 (container builders leak decoded elements on mid-loop error).

- [ ] Read each finding's full entry (evidence + remediation + acceptance criteria) in SECURITY_GAP_ANALYSIS.md and QUALITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests** reproducing: (a) deeply-nested CBOR tags (`0xC0` repeated) decode without crashing and instead hit the depth limit returning `error.MaxDepthExceeded` (or the module's existing depth error); (b) a definite-length array/map header claiming a huge count against a short buffer returns a parse error WITHOUT allocating that count up front and without leaking; (c) decoding CBOR NaN/Infinity then calling the public free does NOT free static memory (use a tracking/failing allocator or ensure the lexeme is heap-owned or marked non-owned); (d) encoding `std.math.minInt(i64)` does not panic.
- [ ] **Run** `zig build test` — expect the new tests to FAIL.
- [ ] **Implement** the minimal fixes: thread the existing depth counter through `decodeTagged`/tag decode and the streaming decoder; cap/stream the definite-length allocation (allocate incrementally or validate against remaining bytes / a `max_elements` bound and `errdefer` free already-decoded children); make NaN/Infinity decode own its lexeme consistently (or set a flag so free skips static literals); guard `i64` min negation in the encoder.
- [ ] **Run** `zig build test-all` — expect PASS. Run `zig build fmt-check`.
- [ ] Mark SEC-0001, SEC-0006, SEC-0009, QUAL-0001, QUAL-0007, QUAL-0008, QUAL-0019, and the CBOR part of QUAL-0016 as `Closed (cycle 1)` with resolution notes.

### Task 2: Unmarshal free-safety & decode leaks

**Files:**

- Modify: `src/unmarshal.zig`
- Test: co-located `test` blocks in `src/unmarshal.zig`

**Findings to close:** QUAL-0005 (`@enumFromInt` panics on valid-but-out-of-range integer enum value — mirror at both sites), QUAL-0011 (generic `free` double-frees the interior `digits` pointer of cloned/parsed Numbers), QUAL-0015 (struct decode leaks already-populated owning fields when a later field fails), the unmarshal portion of QUAL-0016, and the `unmarshal.zig` tree-walker depth bound from SEC-0021.

- [ ] Read the full entries in QUALITY_GAP_ANALYSIS.md and SECURITY_GAP_ANALYSIS.md (SEC-0021).
- [ ] **Write failing tests:** (a) unmarshaling an integer outside the enum's defined tags returns `error.InvalidEnumValue` (or similar) instead of panicking — for both call sites; (b) the public `free` on a `Value` whose `Number` was produced via `cloneValue` (interior `digits` aliasing `lexeme`) does not double-free (use a failing/tracking allocator); (c) a struct decode that fails on field N frees the owning fields 0..N-1 (no leak — assert with a tracking allocator); (d) a maliciously deep value tree passed to the clone/walk path returns a depth error instead of overflowing the stack.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: validate enum range with `std.meta`/`inline for` over `@typeInfo(...).@"enum".fields` before `@enumFromInt`; align the public `free` with the existing `freeClonedValue`/`freeValue` guard so interior `digits` is not freed separately; add `errdefer` cleanup of already-populated fields in struct decode; add a depth parameter/bound to the recursive walker.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark QUAL-0005, QUAL-0011, QUAL-0015, unmarshal part of QUAL-0016, and unmarshal part of SEC-0021 `Closed (cycle 1)`.

### Task 3: Async/streaming parser correctness & dangling pointers

**Files:**

- Modify: `src/async.zig`
- Test: co-located `test` blocks in `src/async.zig`

**Findings to close:** QUAL-0003 / PERF-0006 (async `parseNumber` returns lexeme/digits aliasing the growable input buffer → dangling after `deinit`; streaming parser retains entire input forever), QUAL-0013 (incremental object parsing drops nested-container members — `pending_key` never set), QUAL-0023 / GAP-0003 (`AsyncIterator.next` stub always returns `null`), QUAL-0025 (async `parseString` emits invalid UTF-8 for surrogate-pair escapes).

- [ ] Read entries in QUALITY_GAP_ANALYSIS.md, PERF_GAP_ANALYSIS.md, GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) feed a number across chunk boundaries, take the returned Value, free/advance the parser's input, and assert the number's bytes are still valid (i.e. duped, not aliasing) — or assert numbers are duped like strings; (b) feed an object containing a nested array/object incrementally and assert all members are present; (c) `AsyncIterator` over a stream of JSON values yields each value (not `null`); (d) async `parseString` of `"😀"` yields the correct 4-byte UTF-8 (😀).
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: dupe number lexeme/digits like strings do (own the bytes); set `pending_key` correctly for nested containers; implement `AsyncIterator.next` to actually parse/yield; combine surrogate pairs before UTF-8 encoding. If full streaming-input compaction (PERF-0006) is out of scope for a minimal safe fix, at minimum eliminate the dangling-pointer hazard and note the compaction as a follow-up in the doc.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark QUAL-0003, QUAL-0013, QUAL-0023, QUAL-0025, PERF-0006 (dangling part), GAP-0003 `Closed (cycle 1)`.

### Task 4: JSON-LD use-after-free, leaks, recursion & global state

**Files:**

- Modify: `src/jsonld.zig`
- Test: co-located `test` blocks in `src/jsonld.zig`

**Findings to close:** QUAL-0002 (cache eviction frees the key then hashes the freed key in `remove` → UAF), SEC-0018 (`processContext` recursion over nested `@context` arrays unbounded → stack overflow), SEC-0019 (`generateNodeMap` O(n²) deep-clone + duplicate-`@id` overwrite leak), QUAL-0020 (success paths leak owned value trees), QUAL-0032 (`blank_node_counter` file-global mutable, unsynchronized, never reset). Also document GAP-0004 (remote context loader is a no-op) and SEC-0015 (external `$ref`/context SSRF) — see note.

- [ ] Read entries in QUALITY_GAP_ANALYSIS.md and SECURITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) drive the context cache past `max_cache_size` (default 100) and assert no UAF/double-free under a tracking allocator; (b) a deeply-nested `@context` array hits a depth bound returning an error instead of crashing; (c) `generateNodeMap` with duplicate `@id` does not leak (tracking allocator); (d) a successful expand/compact frees all owned intermediates (tracking allocator, no leak).
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: in cache eviction, `remove` using the key BEFORE freeing it (capture the stored key, remove from map, then free); add a depth bound to `processContext`; fix the dup-`@id` leak and free intermediates; move `blank_node_counter` into the per-call/per-document state struct (or document + guard) so it is not a shared global.
- [ ] **Note (no network):** Do NOT implement live network fetching for remote contexts/`$ref` (SSRF). For GAP-0004/SEC-0015, make the no-op behavior explicit (return `error.RemoteContextLoadingDisabled` or require a caller-supplied loader callback) and document it. Mark GAP-0004 as `Closed (cycle 1) — by-design: remote loading requires explicit opt-in loader` and SEC-0015 as `Closed (cycle 1) — mitigated: no implicit network I/O`.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark QUAL-0002, QUAL-0020, QUAL-0032, SEC-0018, SEC-0019, GAP-0004, SEC-0015 `Closed (cycle 1)`.

---

## Priority 1 — DoS & reachable panics (High)

### Task 5: Number parsing safety & correctness

**Files:**

- Modify: `src/number.zig`, `src/patch.zig`
- Test: co-located `test` blocks in each

**Findings to close:** SEC-0003 (`isMultipleOf` zero-pads by attacker exponent diff → multi-GB alloc), SEC-0004 / QUAL-0012 (exponent accumulation overflows `i32` → panic on default parse path), SEC-0010 (`bigIntMod`/`stringToU64` overflow on large `multipleOf` divisor), SEC-0012 / PERF-0004 (O(n²) leading-zero strip via `orderedRemove(0)`; per-number double alloc), GAP-0007 (`diffPatch` compares numbers by lexeme instead of value).

- [ ] Read entries in SECURITY_GAP_ANALYSIS.md, QUALITY_GAP_ANALYSIS.md, PERF_GAP_ANALYSIS.md, GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) `json.parse("1e9999999999")` returns a parse/range error instead of panicking; (b) `isMultipleOf` (via schema or directly) with `1e2000000000` does not attempt a multi-GB allocation — returns a result/error in bounded time/memory; (c) `bigIntMod`/`stringToU64` on an over-`u64` divisor returns an error rather than overflowing; (d) leading-zero normalization of a long all-zeros mantissa is not O(n²) (functional assertion on the normalized result; the perf fix is verified by avoiding `orderedRemove(0)` in a loop); (e) `diffPatch` treats `1.0` and `1` (and `10e-1`) as equal numbers (no spurious replace op).
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: cap exponent magnitude (reject/clamp beyond a sane bound, e.g. saturating into the float-range with an explicit error for absurd magnitudes) using checked arithmetic instead of wrapping `i32`; in `isMultipleOf`, bound or restructure to avoid materializing attacker-sized zero strings (compare via exponent math / big-int without zero-padding, or reject divisors/instances beyond a bound); use checked conversion in `stringToU64`/`bigIntMod`; replace the front-`orderedRemove` loop with an offset/slice; make `diffPatch` use `Number.compare` for numeric equality.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark SEC-0003, SEC-0004, SEC-0010, SEC-0012, QUAL-0012, PERF-0004, GAP-0007 `Closed (cycle 1)`.

### Task 6: Tokenizer / streaming safety & number correctness

**Files:**

- Modify: `src/tokenizer.zig`
- Test: co-located `test` blocks in `src/tokenizer.zig`

**Findings to close:** SEC-0002 / QUAL-0027 (streaming `readValue` recursion unbounded; `TokenizerOptions.max_depth` declared but never read), SEC-0013 (reader tokenizer appends UTF-8 continuation bytes without validating), SEC-0014 / GAP-0001 (streaming tokenizer mis-normalizes fractional numbers — uses integer part only while adjusting `exp10`), QUAL-0014 (ReaderTokenizer reports real `IoError` as clean EOF).

- [ ] Read entries in SECURITY_GAP_ANALYSIS.md, QUALITY_GAP_ANALYSIS.md, GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) `readValueFromReader` on deeply-nested `[[[…` enforces `max_depth` and returns `error.MaxDepthExceeded` instead of overflowing; (b) reader tokenizer rejects invalid UTF-8 continuation bytes with an error; (c) `readValue("3.14")` yields a `Number` that `Number.compare`-equals the canonical `parse("3.14")` (digits include the fraction, exp10 correct); (d) a reader that returns an IoError surfaces an error, not EOF.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: thread a depth counter through `readValue`/`readArray`/`readObject` and enforce `options.max_depth`; validate UTF-8 continuation bytes; build `Number.digits` from the full mantissa (integer + fraction) with correct `exp10`; distinguish IoError from EOF.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark SEC-0002, SEC-0013, SEC-0014, QUAL-0014, QUAL-0027 (streaming part), GAP-0001 `Closed (cycle 1)`.

### Task 7: Regex engine correctness & ReDoS bounds

**Files:**

- Modify: `src/regex_ecma262.zig`
- Test: co-located `test` blocks in `src/regex_ecma262.zig`

**Findings to close:** GAP-0002 (alternation `|` and groups `(`,`)` are no-ops → `^(cat|dog)$` rejects valid input; corrupts schema `pattern` validation), SEC-0005 (`{n}`/`{n,m}` bounded repetition expands without a cap → compile-time OOM), SEC-0008 (matcher tries every start position with a fresh step budget → O(n·max_steps)).

- [ ] Read entries in GAP_ANALYSIS.md and SECURITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) `^(cat|dog)$` matches `"cat"` and `"dog"` and rejects `"cow"`; nested/grouped alternation `^(a|b)(c|d)$` works; (b) compiling `"a{1000000000}"` returns `error.PatternTooLarge` (or a documented cap error) instead of OOM — apply the same cap already used for `{n,}` to `{n}`/`{n,m}`; (c) a pathological pattern+input does not exceed a global step budget (returns a bounded result/error) — verify the budget is shared across start positions, not reset per position.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement:** add alternation/group support to the compiler/matcher (this is the substantive one — implement `|` split and `(`…`)` grouping with the existing instruction model; if full capture groups are large, implement non-capturing grouping + alternation which is what `pattern` validation needs, and note capture-group semantics if deferred); cap `{n}`/`{n,m}` repetition counts; make the step budget global per match call.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark GAP-0002, SEC-0005, SEC-0008 `Closed (cycle 1)`.

### Task 8: JSONPath safety

**Files:**

- Modify: `src/jsonpath.zig`
- Test: co-located `test` blocks in `src/jsonpath.zig`

**Findings to close:** SEC-0011 (query recursion unbounded over arbitrary `Value` depth → stack overflow), SEC-0017 (slice step accumulation overflows `i64` → panic), QUAL-0024 (negative index `minInt(i64)` panics on negation), QUAL-0028 (malformed filters match everything; negative/zero slice steps silently return empty — correctness).

- [ ] Read entries in SECURITY_GAP_ANALYSIS.md and QUALITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) a JSONPath query against a deeply-nested value enforces a depth bound (error, no crash); (b) a slice like `$[1::9223372036854775807]` does not panic (checked step arithmetic); (c) negative index `minInt(i64)` does not panic; (d) a malformed filter expression returns an error / matches nothing rather than matching everything; negative/zero slice steps behave per spec (negative step reverses; zero step is an error).
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: add a recursion depth bound; use checked/saturating arithmetic for slice step and negative-index negation; treat malformed filters as errors; implement negative-step slicing or reject zero step explicitly.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark SEC-0011, SEC-0017, QUAL-0024, QUAL-0028 `Closed (cycle 1)`.

### Task 9: Time conversion safety

**Files:**

- Modify: `src/time.zig`
- Test: co-located `test` blocks in `src/time.zig`

**Findings to close:** SEC-0007 (`daysToDate` year loop + `i32` year overflow / negative `@intCast` from an untrusted timestamp number → panic / unbounded loop).

- [ ] Read the SEC-0007 entry in SECURITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) `Timestamp.jsonUnmarshal` of an absurd Unix-seconds value (e.g. very large positive and very large negative) returns an `error.OutOfRange` (or clamps to a documented bound) instead of panicking; (b) the year computation does not loop an attacker-controlled number of iterations (bounded / closed-form).
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement:** validate the timestamp range before conversion; use checked conversion instead of `@intCast`; replace the year-by-year loop with a bounded/closed-form computation or cap the supported range with an explicit error.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark SEC-0007 `Closed (cycle 1)`.

### Task 10: Parallel chunking correctness & init safety

**Files:**

- Modify: `src/parallel.zig`
- Test: co-located `test` blocks in `src/parallel.zig`

**Findings to close:** SEC-0016 / PERF-0007 (chunking drops the input tail then reads never-written `results.success` → validation bypass + uninitialized read; per-call pool mutex), QUAL-0004 (`getPool` panics on thread-pool init failure → crashes library callers).

- [ ] Read entries in SECURITY_GAP_ANALYSIS.md, PERF_GAP_ANALYSIS.md, QUALITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) a parallel validate/parse over input whose length is not a multiple of the chunk count processes the ENTIRE input (no silently-dropped tail) and never reads uninitialized results; (b) `getPool`/init returning an error is propagated as an error rather than `@panic`.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: fix chunk boundary math to cover the tail (e.g. last chunk extends to end / ceil division with bounds); initialize the results array (or only read written entries); return an error from pool init instead of `@panic`.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark SEC-0016, PERF-0007 (correctness part), QUAL-0004 `Closed (cycle 1)`.

### Task 11: Schema validation correctness

**Files:**

- Modify: `src/schema.zig`
- Test: co-located `test` blocks in `src/schema.zig`

**Findings to close:** QUAL-0009 (unresolved `$ref` silently treated as "no constraint" → validation bypass), QUAL-0010 (`if`/`not`/`anyOf`/`oneOf`/`contains` swallow `OutOfMemory` and derive a verdict from it). Do NOT edit number.zig or regex_ecma262.zig (owned by Tasks 5/7); the multipleOf and pattern DoS are fixed there.

- [ ] Read entries in QUALITY_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) a schema referencing an unresolvable `$ref` causes validation to FAIL (or surface an error), not silently pass; (b) an `anyOf`/`oneOf`/`if`/`not`/`contains` branch that hits `OutOfMemory` propagates the error instead of being treated as a (mis)match — simulate with a failing allocator and assert the error propagates rather than producing a verdict.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement:** treat unresolved `$ref` as a validation error (or fail-closed); propagate `error.OutOfMemory` from the combinator evaluators instead of catching it into a boolean.
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark QUAL-0009, QUAL-0010 `Closed (cycle 1)`.

### Task 12: Encode/Emitter output safety & latent breaks

**Files:**

- Modify: `src/encode.zig`, `src/emitter.zig`
- Test: co-located `test` blocks in each

**Findings to close:** QUAL-0006 (`toValue` formats into a 32-byte buffer with `catch unreachable` → reachable panic), QUAL-0017 (`encodeFmtFormatter` silently truncates beyond 4096 bytes), QUAL-0018 (`encodeInt` called with two args but declared with three — latent compile break / dead path), SEC-0020 (U+2028/U+2029 emitted raw → JS string-literal breakout; escape path uses non-validating decoder), the encode/emitter tree-walker depth bound from SEC-0021, PERF-0005 (stringify output buffer never pre-reserved — opportunistic, low risk).

- [ ] Read entries in QUALITY_GAP_ANALYSIS.md, SECURITY_GAP_ANALYSIS.md, PERF_GAP_ANALYSIS.md.
- [ ] **Write failing tests:** (a) `toValue` on a value whose formatted form exceeds 32 bytes does not panic (returns the full value or an error); (b) `encodeFmtFormatter` on >4096-byte output is not silently truncated; (c) the `encodeInt` call-site/arity mismatch is corrected and exercised by a test that compiles and round-trips; (d) emitting a string containing U+2028/U+2029 escapes them (``/``) so output is safe to embed in JS; the escape path validates UTF-8; (e) serializing a maliciously deep value tree returns a depth error instead of overflowing.
- [ ] **Run** `zig build test` — expect FAIL.
- [ ] **Implement** minimal fixes: grow the `toValue` buffer dynamically or bound with an error; stream/grow formatter output instead of a fixed 4096 cap; fix the `encodeInt` arity; escape U+2028/U+2029 and use a validating UTF-8 decoder on the escape path; thread a depth bound through the serialize/clone walkers; pre-reserve stringify output capacity (PERF-0005).
- [ ] **Run** `zig build test-all` — expect PASS. `zig build fmt-check`.
- [ ] Mark QUAL-0006, QUAL-0017, QUAL-0018, SEC-0020, encode/emitter part of SEC-0021, PERF-0005 `Closed (cycle 1)`.

---

## Priority 2 — Performance (hot path)

### Task 13: Strict-parser hot-path performance

**Files:**

- Modify: `src/parser.zig`
- Test: co-located `test` blocks in `src/parser.zig` (correctness must not regress)

**Findings to close:** PERF-0001 (strict parser never uses the SIMD infra it ships), PERF-0002 (every string built byte-by-byte into a growing ArrayList with no `ensureTotalCapacity`), PERF-0003 (a `StringHashMap` constructed per object on the arena and never reclaimed; small objects should dedup via linear scan), PERF-0009 (`Value`/`Number` ~48 B copied by value — opportunistic). Do NOT change public Value layout in a breaking way; keep all existing parse tests green.

- [ ] Read entries in PERF_GAP_ANALYSIS.md.
- [ ] **Write tests/benches:** ensure existing parse correctness tests cover escapes, large objects, nested structures (add cases if thin). Add a parse-throughput micro-bench or reuse `zig build bench-parallel`; record a before number.
- [ ] **Implement** minimal, correctness-preserving optimizations: fast-path string scan that `dupe`s the no-escape span (use the existing `scanStringSIMD`/`skipWhitespaceSIMD` from simd.zig) with `ensureTotalCapacity` on the escaped path; switch per-object dedup to a linear scan below a small-object threshold, falling back to the hash map for large objects. Treat PERF-0009 as optional; only change if it does not break the public API.
- [ ] **Run** `zig build test-all` — expect PASS (correctness unchanged). Record after-number; confirm no regression.
- [ ] Mark PERF-0001, PERF-0002, PERF-0003 `Closed (cycle 1)`; PERF-0009 `Closed` or `Deferred` with rationale.

---

## Priority 3 — Hygiene, dead code, docs, examples

### Task 14: Hygiene, error-set consistency, docs & examples build

**Files:**

- Modify: `src/encode.zig` is OWNED BY TASK 12 — do NOT touch it here. This task owns: `src/jsonl.zig` (only if `findAllStrings` lives there; otherwise the file that defines it), the file defining `getFeatures` and `ValidationReport`, the docs under `docs/`, `README.md`, and `examples/`.
- Create: `examples/build.zig.zon`
- Test: co-located tests where applicable

**Findings to close:** QUAL-0021 (`getFeatures` non-atomic cache write but doc claims thread-safe), QUAL-0022 (`findAllStrings` uses obsolete managed ArrayList API — dead/broken code), QUAL-0026 (`ValidationReport` has no `deinit`), QUAL-0029 (`OutOfMemory` masked as `JsonParse`/`InvalidFormat`/`InvalidPath`), QUAL-0030 (inconsistent error sets on public API), QUAL-0031 (missing doc comments on public API), GAP-0005 (examples don't build — missing `examples/build.zig.zon`), GAP-0008 (API.md signatures drift from implementation).

- [ ] Read entries in QUALITY_GAP_ANALYSIS.md and GAP_ANALYSIS.md. First `grep` to locate the exact file/line for each symbol; only edit those files (and confirm none are owned by Tasks 1–13 — if a symbol lives in a Task 1–13 file, report it for that task instead of editing here).
- [ ] **GAP-0005 (do this first, it's mechanical):** create `examples/build.zig.zon` declaring the `json` dependency the way `examples/build.zig:11` expects (path dependency to `..`), then run `cd examples && zig build` and confirm the examples compile. Add a CI-friendly note.
- [ ] **QUAL-0022:** fix or delete `findAllStrings` (port to the unmanaged ArrayList API the rest of the codebase uses, or remove if truly dead — confirm no references first).
- [ ] **QUAL-0026:** add a `deinit` to `ValidationReport` that frees what it owns; update call sites/docs.
- [ ] **QUAL-0029 / QUAL-0030:** stop masking `error.OutOfMemory` (let it propagate in its own error set); reconcile public error sets to a documented, consistent set. Keep changes minimal and backwards-compatible where possible; where an error type must change, update docs.
- [ ] **QUAL-0021:** either make the `getFeatures` cache write correct under concurrency (atomic/guarded) or correct the doc comment to state it is not thread-safe — pick the minimal honest fix.
- [ ] **QUAL-0031 / GAP-0008:** add doc comments to the public API symbols that lack them and reconcile `docs/API.md` signatures with the actual implementation (fix the docs to match code, or code to match docs where the code is wrong and low-risk).
- [ ] **Run** `zig build test-all`, `cd examples && zig build`, and `zig build fmt-check` — expect PASS.
- [ ] Mark QUAL-0021, QUAL-0022, QUAL-0026, QUAL-0029, QUAL-0030, QUAL-0031, GAP-0005, GAP-0008 `Closed (cycle 1)`.

---

## Deferred / out-of-scope notes

- **GAP-0006 (CBOR datetime/bignum tag round-trip + `use_definite_length` option):** a feature addition, not a safety bug. If Task 1 can add the documented `EncodeOptions` fields and basic tag round-trip cheaply, do so; otherwise mark `Deferred — feature` with a clear note. The safety of tag DECODING (depth, leaks) is mandatory and handled in Task 1.
- **PERF-0008 (SIMD find-first scalarizes; isMultipleOf per-call alloc):** the isMultipleOf alloc is addressed by Task 5; the SIMD find-first micro-opt is optional — mark `Deferred` if not done in Task 13.

## Final integration step (orchestrator, after all tasks)

- [ ] Run the FULL gate from repo root: `zig build`, `zig build test-all`, `zig build fmt-check`, and `cd examples && zig build`. All must pass.
- [ ] Confirm every finding in all five docs is `Closed`/`Deferred` (no stray `Open`).
- [ ] Commit on a branch (not main) with a clear message enumerating closed finding IDs.
- [ ] Proceed to Cycle 2: re-run the audit + appsec review; if they surface NEW findings, write a Cycle-2 plan and repeat.
