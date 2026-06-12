# Application Security Review — devnw/zig/json

Defensive, evidence-first appsec code review of the Zig JSON/CBOR library, grounded
in **OWASP Top 10:2025** and **CIS Controls v8.1.2**, adapted for a
**parser/serializer library** whose primary threat is **untrusted input** rather than
a web application. Every finding cites `file:line` with the load-bearing code.

- **Reviewer role:** independent appsec pass over an existing `SECURITY_GAP_ANALYSIS.md`
  (15 findings) and `QUALITY_GAP_ANALYSIS.md` (32 findings).
- **Date:** 2026-06-11 · **Commit context:** `main` @ 284b139 · **Zig:** min 0.15.2
- **Threat model:** an attacker fully controls the JSON / CBOR / JSON-LD / JSONPath /
  JSON Pointer / JSON Patch / pattern / schema / timestamp bytes (and, for the
  `Value`-taking APIs, the in-memory `Value` tree) handed to the public API. No
  network, auth, or tenancy boundary exists inside the library itself.
- **Build-mode note:** Zig integer overflow, negative-to-unsigned `@intCast`,
  unsigned underflow, `@truncate`, out-of-range `@enumFromInt`, and
  `catch unreachable` on a fallible op are **safety-checked panics** in `Debug` /
  `ReleaseSafe` (reachable DoS) and **undefined behavior** in `ReleaseFast` /
  `ReleaseSmall`. Either way the attacker controls the trigger, so they are treated
  as reachable security defects.

---

## 1. Summary & risk posture

**Overall risk posture: HIGH for any service that feeds untrusted bytes to this
library in its current state, driven by remotely-triggerable crashes and
memory-corruption — NOT by data exfiltration.** The library performs no I/O, auth,
or crypto, so the classic web-app OWASP categories (A01/A02/A07/A09) are largely
out of scope; the real exposure is **A04 Insecure Design / resource-exhaustion DoS**,
**A05 / A03 improper input handling**, and **A08 Software & Data Integrity /
memory-safety** reachable from a single malicious document.

- **Existing `SECURITY_GAP_ANALYSIS.md`: all 15 findings (SEC-0001..SEC-0015)
  independently CONFIRMED, 0 disputed.** Each was verified against the cited code.
  The five High items (unbounded CBOR tag recursion, unbounded streaming-tokenizer
  recursion with a dead `max_depth`, `multipleOf` multi-GB zero-pad, `i32` exponent
  overflow on the default parse path, and uncapped regex `{n}` expansion) are real
  and remotely triggerable by tiny inputs.
- **The security pass MISSED the library's most severe memory-safety bugs** —
  invalid-free of a static literal, use-after-free, dangling pointer, and double-free
  — which the *quality* pass caught (QUAL-0001/0002/0003/0011). From an appsec lens
  these are **Critical A08 memory-corruption** defects reachable from untrusted CBOR/
  async input and MUST be security-tracked (see §5). They are confirmed here.
- **6 NET-NEW findings** not in either document were found and confirmed by code
  reading; they are appended to `SECURITY_GAP_ANALYSIS.md` as **SEC-0016..SEC-0021**.
  Highlights: parallel chunking silently drops the input tail and reads
  uninitialized results (validation-bypass + illegal `bool` load); a JSONPath slice
  step overflows `i64` and panics; JSON-LD `@context` array nesting recurses
  unboundedly; serialization/clone tree-walkers lack a depth bound; and U+2028/U+2029
  pass through unescaped (JS-context breakout).
- **Confidence: High** for the memory-safety and integer/recursion DoS findings
  (direct code evidence, deterministic triggers). **Medium** for severity weighting
  of the parallel and emitter-encoding items (impact depends on caller integration).
- **No secrets, credentials, crypto misuse, or supply-chain tampering** were found in
  the source. Dependency pinning is sound (§3, A06).

---

## 2. Scope & methodology

**In scope (reviewed):** `src/*.zig` — parser.zig, tokenizer.zig, number.zig,
unicode.zig, simd.zig, schema.zig, schema_gen.zig, regex_ecma262.zig, jsonpath.zig,
pointer.zig, patch.zig, unmarshal.zig, encode.zig, emitter.zig, cbor.zig, jsonld.zig,
time.zig, jsonl.zig, async.zig, parallel.zig, uri.zig, json.zig, debug.zig
(~21.3k LOC); `build.zig.zon` dependency pins.

**Out of scope:** runtime behavior under fuzzing (no execution performed), the two
git dependencies' internals (`uri`, `thread_pool` — only their pins were checked),
and integrator code that consumes the library.

**Method:** (1) read both existing gap-analysis docs; (2) independently re-derived
each cited SEC finding from source to confirm or dispute; (3) traced attacker-
controlled input from every public entry point (parse, readValue/reader, cborDecode,
unmarshal, stringify/encode, applyPatch, jsonpath, pointer, JSON-LD expand/compact/
flatten/frame, schema compile/validate, parallel/async) to its sinks, looking
specifically for the library-relevant classes: unbounded recursion, unbounded/eager
allocation from attacker length/exponent fields, `@intCast`/overflow/underflow
panics, `catch unreachable` on fallible ops, use-after-free / double-free / invalid
free, type confusion in deserialization, missing output escaping, SIMD over-read, and
data races on shared globals; (4) mapped each to OWASP 2025 + CWE; (5) wrote net-new
findings back to `SECURITY_GAP_ANALYSIS.md` as SEC-NNNN entries.

**OWASP 2025 applicability for a library:**

| Category | Applicability here |
|----------|--------------------|
| A03 Software Supply Chain Failures | Dependency pins (build.zig.zon) — reviewed, sound. |
| A04 Insecure Design (resource exhaustion / DoS) | **Primary risk.** Recursion, eager allocation, ReDoS-adjacent, quadratic algorithms. |
| A05 Injection / improper input handling | Malformed JSON/CBOR, unicode/surrogate handling, control-char/U+2028 in emitter output. |
| A08 Software & Data Integrity | **Primary risk.** Deserialization memory-safety, type confusion, integer/index math. |
| A10 Mishandling of Exceptional Conditions | OOM/error swallowing → wrong verdict, silent truncation, uninitialized reads. |
| A01/A02/A06(config)/A07/A09 | N/A inside the library (no auth, sessions, config surface, or logging of secrets). |

---

## 3. Findings

### 3a. Verdicts on existing `SECURITY_GAP_ANALYSIS.md` findings — all CONFIRMED

| ID | Sev | Appsec verdict | Evidence re-checked |
|----|-----|----------------|---------------------|
| SEC-0001 | High | **CONFIRMED** | cbor.zig:728-743 `decodeTagged` recurses into `decodeValue` with no `self.depth++`; `decodeArray`/`decodeMap` (623/670) do increment, so `0xC0…` tag runs bypass `max_depth` → stack overflow. |
| SEC-0002 | High | **CONFIRMED** | `max_depth` appears only at tokenizer.zig:66 & 902 (struct defaults), never read; `readValue/readArray/readObject` (501/602/628) + reader variants (1394/1410/1436) recurse with no depth arg. |
| SEC-0003 | High | **CONFIRMED** | number.zig:186 `for (0..@intCast(exp_diff))` appends `'0'` via `page_allocator`; `exp_diff` derived from attacker `exp10` → multi-GB. Reached from schema.zig `multipleOf`. |
| SEC-0004 | High | **CONFIRMED** | number.zig:58 `exp_val = exp_val*10 + …` (i32) and :65 `exp10 -= @intCast(frac_digits)`; tokenizer.zig:577 identical. Overflows/panics on `1e9999999999`. |
| SEC-0005 | High | **CONFIRMED** | regex_ecma262.zig:220/229 `min/max = *10 + …` uncapped; only `{n,}` capped at 1000 (:233); :253-254 expands `optional_count` copies. |
| SEC-0006 | Medium | **CONFIRMED** | cbor.zig:636/683 `alloc(json.Value/Member, @intCast(length))` before any length-vs-remaining check; 32-bit cast panic. |
| SEC-0007 | Medium | **CONFIRMED** | time.zig:184 accepts any `i64` from `value.num.lexeme`; :140/164 `@intCast(date.year)`→u32 panics on negative year; `daysToDate` year loop. |
| SEC-0008 | Medium | **CONFIRMED** | regex_ecma262.zig:283-289 `executeMatch` calls `runNFA` per start position, each a fresh `max_steps`; `runNFA` uses `page_allocator` (:292). O(n·max_steps). |
| SEC-0009 | Medium | **CONFIRMED** | cbor.zig:637/684 `errdefer free(items/members)` frees only the slab; decoded children leak on mid-loop failure (indefinite path at 648/701 frees correctly). |
| SEC-0010 | Medium | **CONFIRMED** | number.zig:200/205 `remainder*10` and `result*10` overflow `u64` for large `multipleOf` divisor → panic / wrong modulus. |
| SEC-0011 | Low | **CONFIRMED** | jsonpath.zig:457/529 `recursiveDescend` recurses to instance depth; bounded today only by the parser's 256 cap. |
| SEC-0012 | Low | **CONFIRMED** | number.zig:83-85 `orderedRemove(0)` in a loop → O(n²) on crafted lexeme via exported `parseNumber`. |
| SEC-0013 | Low | **CONFIRMED** | tokenizer.zig:1197-1203 reader appends UTF-8 continuation bytes after only `utf8SeqLen(lead)`; no `decodeUtf8` validation (unlike in-memory path). |
| SEC-0014 | Low | **CONFIRMED** | tokenizer.zig:588-592 both `digits` branches return `lexeme[start..int_end]` (integer part only); comment confirms the fraction is dropped → wrong `Number`. |
| SEC-0015 | Info | **CONFIRMED** (severity apt) | json.zig:373 `ResolveFn` hands attacker `$ref` URIs to the integrator resolver; SSRF risk is integrator-side. Info is the correct rating for a library. |

**Disputed: none.** Two minor nuances, neither changes severity: SEC-0004's secondary
`@intCast(frac_digits)` panic is the same root cause flagged in QUAL-0012; SEC-0008's
`page_allocator` detail is accurate and compounds the cost.

### 3b. NET-NEW findings (added as SEC-0016..SEC-0021)

#### SEC-0016 — Parallel chunking drops the input tail; tally reads never-written results · Medium · A04/A10 · CWE-457, CWE-755 · Confidence High

- **Evidence:** parallel.zig:89 `chunk_size = @max(THRESHOLD, lines.len / MAX_CHUNKS)` (MAX_CHUNKS=64); loop at :102 `while (i < lines.len and n < MAX_CHUNKS)`; tally at :129 `for (results) |r|`. Same shape in `parallelArrayProcess` (:199) and `parallelSum` (:286 reads only `chunks[0..n]`).
- **Exploit scenario:** Integer truncation makes `64 * (len/64) < len` for any `len >= 1024` not divisible by 64; the loop hits the chunk cap with the trailing `len mod 64` entries unassigned. 2000 lines → 1984 processed, **16 silently skipped**. The tally then reads those never-written `LineResult.success` fields. For callers validating untrusted lines this is a validation bypass; if `results` was allocated `undefined`, reading the uninitialized `bool` is a safety-checked panic.
- **Remediation:** ceiling-divide (`(len + 63)/64`) or fold the tail `[i..len]` into the last chunk; assert full coverage post-loop.
- **Test:** 2000-line batch with sentinel-filled results asserts every entry overwritten; `parallelSum` of 2000 values equals the sequential sum.

#### SEC-0017 — JSONPath slice `i += step` overflows `i64` → panic · Medium · A04 · CWE-190 · Confidence High

- **Evidence:** jsonpath.zig:433 `const step = segment.slice_step orelse 1` (i64 from `parseInt`); :445 `while (i < end) : (i += step)`.
- **Exploit scenario:** `$[1:5:9223372036854775807]` over an array of length >= 2 runs once at `i=1`, then `i += maxInt(i64)` overflows in the continue-expression → panic (Debug/ReleaseSafe) / UB (ReleaseFast). Distinct from the known `step<=0`-empty (QUAL-0028) and minInt-single-index (QUAL-0024) items — this is in the `step>0` branch.
- **Remediation:** `i = std.math.add(i64, i, step) catch break;`.
- **Test:** the above query returns the single match (or empty) without panic.

#### SEC-0018 — JSON-LD `processContext` unbounded recursion over nested `@context` arrays · Medium · A04 · CWE-674 · Confidence High

- **Evidence:** jsonld.zig:686 `.arr` branch recurses `try self.processContext(current, ctx)` per element; :638 `.str`→loader branch recurses; no depth field on `Processor`.
- **Exploit scenario:** `{"@context":[[[[ … ]]]]}` reached via expand/compact/flatten/frame drives one stack frame per nesting level → SIGSEGV. Loader returning a URL-string context can also recurse (cycle). Not covered by QUAL-0027 (which lists expand/compact/frame internals, not `processContext`).
- **Remediation:** thread a depth limit through `processContext`; reject loader cycles.
- **Test:** expanding a 1e5-deep nested `@context` array errors instead of crashing.

#### SEC-0019 — `generateNodeMap` O(n²) deep-clone amplification + duplicate-`@id` leak · Medium · A04 · CWE-1050, CWE-401 · Confidence High

- **Evidence:** jsonld.zig:956 `cloneValue(self.allocator, element)` deep-clones the whole subtree; :962 recurses into each child cloning the same descendants again; :957 `node_map.put(key, value)` overwrites on duplicate key.
- **Exploit scenario:** A linear `@id` chain of depth N (`{"@id":1,"x":{"@id":2,…}}`) clones ~N²/2 bytes via `flatten()` — quadratic memory from a linear document. A duplicate `@id` overwrites the map entry, leaking the prior key and cloned subtree; repeated large duplicates exhaust memory.
- **Remediation:** store references / move ownership; merge (and free the loser) on duplicate `@id`.
- **Test:** depth-N chain stays O(n) memory; duplicate-`@id` document is leak-clean.

#### SEC-0020 — U+2028/U+2029 emitted raw (JS-context breakout); non-validating escape decoder · Low · A03/A05-adjacent · CWE-79, CWE-116 · Confidence High

- **Evidence:** emitter.zig:253 escapes all `c < 0x20` (good — no NUL/control injection), but :259 only escapes `>= 0x80` when `escape_non_ascii` is set; otherwise :288 `writeByte(c)` emits U+2028/2029 (E2 80 A8/A9) verbatim. encode.zig:639 mirrors this. The `escape_non_ascii` path at :273 uses local `unicode.decodeUtf8`, which does not reject surrogates / `>0x10FFFF`.
- **Exploit scenario:** library JSON embedded in `<script>` or JSONP — an attacker string with U+2028 terminates the JS string literal (XSS-class). The non-validating decoder additionally yields malformed `\uXXXX` surrogate escapes for out-of-range code points in hand-built values (interop bug; not memory-unsafe — `@intCast` to u16 stays in range).
- **Remediation:** always escape U+2028/U+2029; validate the decoded code point (or use `std.unicode.utf8Decode`).
- **Test:** stringifying a string with U+2028 yields ``; out-of-range code point errors or emits a replacement.

#### SEC-0021 — Serialization/clone tree-walkers recurse with no depth bound · Medium · A04 · CWE-674 · Confidence High

- **Evidence:** emitter.zig:329 `emitValue` (`.arr`/`.obj` recurse), encode.zig:1022 `encodeJsonValue`, unmarshal.zig:735 `cloneValue`, :706 `freeClonedValue` — none track depth.
- **Exploit scenario:** reachable from public `stringify`/`debugJson`/`encode`/`unmarshal` (`.unknown`-capture clone). Parser-produced trees are bounded by `max_depth=256`, but a hand-built `Value` or a tree from a path without the parser cap (e.g. CBOR with raised `max_depth`) overflows the native stack. Extends the QUAL-0027 recursion class to the serialization/clone paths it does not cover.
- **Remediation:** thread a structural depth counter through these walkers; error past a configurable limit.
- **Test:** stringify/encode/clone of a 1e6-deep array errors rather than crashing.

### 3c. A06 Vulnerable & Outdated Components — supply chain (reviewed, low risk)

- **Evidence:** build.zig.zon pins both deps to exact commit SHAs **with content hashes** — `uri` `#01d10ef1…` (`uri-0.1.4-…`) and `thread_pool` `#39528a3e…` (`thread_pool-0.2.4-…`). `minimum_zig_version = 0.15.2`. `paths` is an allowlist.
- **Appsec verdict:** pinning hygiene is **good** — immutable git SHAs + Zig package hashes defeat tag-moving / content-substitution. Residual A06 notes (Low): both deps are first-party (`gitlab.com/devnw/zig/*`) and unaudited here; there is no `build.zig.zon` lockfile-equivalent for transitive deps beyond these two, and no documented update/CVE-intake process (CIS 7.x / 16.x). Recommend a periodic dependency review and recording the audited SHAs.

---

## 4. Confirmed-safe areas reviewed

These were examined and found sound for the stated threat model (negative results
matter — they bound the blast radius):

- **`src/parser.zig`** — recursive descent is correctly bounded by `depth: u16`
  checked against `max_depth` (256) before every value/array/object; surrogate-pair
  handling validates high/low ranges and rejects lone surrogates; multi-byte string
  reads are bounded against `input.len`. (This is why the strict parse path does not
  share SEC-0002.)
- **`src/unicode.zig`** — `decodeUtf8` shift math stays within `u21`; `isValidUtf8Seq`
  rejects overlongs and surrogates. (Note: the *emitter's* escape path does not call
  the validating variant — SEC-0020.)
- **`src/simd.zig`** — every vector loop gates on `pos + VECTOR_SIZE <= input.len`
  with a scalar tail; no over-read found across `skipWhitespaceSIMD`,
  `findStructuralSIMD`, `scanStringSIMD`, `validateStringCharsSIMD`,
  `scanNumberSIMD`, `validateUtf8SIMD`, `countStructurals`. (The non-atomic
  `getFeatures` cache, QUAL-0021, is a separate concurrency note.)
- **`src/pointer.zig`** — JSON Pointer evaluation is iterative (no recursion); array
  indices use `parseInt(usize)` + `idx >= arr.len` bound check; `"-"` and leading-zero
  / oversized indices handled safely; per-token alloc freed via `defer`.
- **`src/uri.zig`** — no percent-decoding present (so the `%XX` injection class does
  not apply); `removeDotSegments` provably terminates (every branch shrinks input);
  `removeLastSegment` guards `pop()` against underflow; all slice offsets in-bounds.
- **`src/jsonl.zig`** — line scanning is bounds-safe; allocation is proportional to
  input; malformed lines yield a clean `error.ParseError`, no crash/infinite loop.
- **`src/patch.zig`** array-index parsing — `parseInt(usize)` + explicit bound checks;
  the reverse `diffArrays` remove loop cannot underflow; `.move`/`.copy` deep-clone
  before remove (no double-free there). (Its recursion/leak/OOM-masking items remain —
  QUAL-0016/0027/0029.)
- **`src/emitter.zig` control-character escaping** — all `0x00`–`0x1F` are escaped
  (`\b`,`\t`,`\n`,`\f`,`\r`,`\u00XX`); **no NUL or control-character injection** into
  output. (The gap is U+2028/2029 only — SEC-0020.)
- **`src/schema_gen.zig`** — allocation is driven by comptime Zig type structure, not
  attacker bytes; its `catch unreachable` on `bufPrint` are into adequately-sized
  buffers. No untrusted-input path.
- **`src/schema.zig` `$ref` recursion** — `validateNode` bounds `$ref`/`$dynamicRef`
  hops at `max_ref_depth` (64). (Its *non-ref* structural recursion and OOM-swallowing
  are tracked as QUAL-0027/0010.)

---

## 5. Systemic / architectural risks

1. **Memory-safety defects the security pass missed (CRITICAL, A08).** The original
   `SECURITY_GAP_ANALYSIS.md` focused on DoS and did not classify the library's
   memory-corruption bugs, which the quality pass caught. From an appsec standpoint
   these are the highest-severity issues and are confirmed here:
   - **Invalid free of a static literal** — cbor.zig:789-794 returns `.num` values
     whose `lexeme`/`digits` point at read-only `"NaN"`/`"Infinity"` literals; the
     mandatory `freeValue` (cbor.zig:821) then `allocator.free`s them. A 3–9 byte
     CBOR float NaN/Inf triggers heap-corruption / invalid-free. (QUAL-0001)
   - **Use-after-free** — jsonld.zig:225 frees the cache key then `remove()`s using
     the freed slice on eviction. (QUAL-0002)
   - **Dangling pointer** — async.zig:819 returns a number `lexeme`/`digits` aliasing
     the growable input buffer, freed by `deinit` before the caller reads it
     (caller-facing UAF at async.zig:1066). (QUAL-0003)
   - **Double-free of an interior pointer** — unmarshal.zig:1264 generic `free` frees
     both `lexeme` and the interior `digits` sub-slice of cloned Numbers. (QUAL-0011)
   - **Reachable `@enumFromInt` / `catch unreachable` / negation panics** — QUAL-0005
     (enum), QUAL-0006 (`toValue` 32-byte buffer), QUAL-0019 (i64-min negation),
     QUAL-0024 (jsonpath minInt index).
   These are already tracked in `QUALITY_GAP_ANALYSIS.md` and will be picked up by the
   gap-closure loop; they are **not** re-duplicated as SEC entries to avoid
   double-tracking, but they should be re-labeled security-critical.

2. **Systemic absence of a structural depth bound (A04/CWE-674).** A single design
   gap — depth limits enforced only in *some* recursive walkers — recurs across
   CBOR tags (SEC-0001), the streaming tokenizer (SEC-0002, with a dead `max_depth`
   field), JSONPath (SEC-0011), JSON-LD `processContext` (SEC-0018) and
   expand/compact/frame (QUAL-0027), schema non-ref recursion (QUAL-0027), patch
   clone/merge/diff (QUAL-0027), and the serialization/clone walkers (SEC-0021). The
   robust fix is a single shared "structural depth" convention threaded through every
   `Value`/wire walker, defaulting to the parser's 256, rather than per-site patches.

3. **Systemic eager/unbounded allocation from attacker-controlled magnitudes
   (A04/A10).** CBOR length fields (SEC-0006), `multipleOf` exponent zero-padding
   (SEC-0003), regex `{n}` expansion (SEC-0005), and JSON-LD clone amplification
   (SEC-0019) all materialize memory sized by an attacker number before validating it
   against available input. Principle: never allocate proportional to an untrusted
   count/exponent without first bounding it by remaining input or a hard cap; never
   use `std.heap.page_allocator` for input-sized work (number.zig and
   regex_ecma262.zig both do).

4. **Systemic integer-math fragility on the parse/validate path (A08/CWE-190).**
   `i32` exponent accumulation (SEC-0004/QUAL-0012), `u64` modulus overflow
   (SEC-0010), `i64` slice-step overflow (SEC-0017), `i64`-min negations
   (QUAL-0019/0024), and year arithmetic (SEC-0007) share a root cause: untrusted
   numeric fields flow into unchecked arithmetic. Use `@addWithOverflow`/`std.math`
   checked ops and clamp/saturate absurd magnitudes.

5. **Error-handling that converts internal failures into wrong answers (A10).** OOM
   swallowed mid-validation flips schema verdicts (QUAL-0010); unresolved `$ref` is
   treated as "no constraint" (QUAL-0009, **validation bypass**); reader `IoError` is
   reported as clean EOF (QUAL-0014, silent truncation); the parallel tail-drop
   (SEC-0016) silently under-processes. For a validation/parsing library these
   integrity failures are security-relevant because downstream code trusts the verdict.

6. **Concurrency hazards under the parallel/async APIs (A08).** `getFeatures`
   non-atomic cache (QUAL-0021), `blank_node_counter` global race (QUAL-0032),
   `getPool` `@panic` (QUAL-0004), plus the SEC-0016 chunking bug — the parallel
   surface is the least mature and should carry explicit "single-threaded unless
   documented" contracts until hardened.

---

## 6. Prioritized remediation plan

**P0 — memory corruption (ship-blockers; A08).** Fix the invalid-free (QUAL-0001),
UAF (QUAL-0002), dangling number pointer (QUAL-0003), and interior double-free
(QUAL-0011) by making every returned `.num` lexeme/`digits` owned (dupe, never alias
input/static), removing-before-free on cache eviction, and special-casing
`Value`/`Number` aliasing in the generic freer. Add `std.testing.allocator`
round-trip + free tests for CBOR NaN/Inf, async numbers, and unknown-capture structs.

**P1 — High-severity remote DoS (A04).** SEC-0001 (CBOR tag depth), SEC-0002
(streaming tokenizer depth + wire up the dead `max_depth`), SEC-0003 (`multipleOf`
zero-pad cap + caller allocator), SEC-0004/QUAL-0012 (checked exponent), SEC-0005
(cap regex `{n}`/`{n,m}` at 1000 with overflow-checked accumulation). Each has a
one-line trigger; fix with depth counters, magnitude caps, and `std.math` checked
arithmetic.

**P2 — Medium DoS, integrity, and net-new (A04/A08/A10).** SEC-0006/0009 (CBOR length
bound + element-leak cleanup), SEC-0007 (civil-date arithmetic + range-check),
SEC-0008 (single global regex step budget + caller allocator), SEC-0010 (`u128`/big
modulus), SEC-0016 (parallel coverage), SEC-0017 (checked slice step), SEC-0018
(JSON-LD context depth), SEC-0019 (clone amplification + dup-`@id`), SEC-0021
(serialization/clone depth), plus QUAL-0009 (unresolved-`$ref` bypass) and QUAL-0010
(OOM→verdict).

**P3 — Low / hardening (A05/A09-adjacent).** SEC-0011/0012/0013/0014 (jsonpath depth,
O(n²) leading-zero, reader UTF-8 validation, dropped fraction), SEC-0020 (U+2028/2029
escaping + validating decoder), and the concurrency contracts (QUAL-0004/0021/0032).

**P4 — design/process (A03/A06, CIS 16.x).** Document the SSRF contract for `$ref`
resolvers (SEC-0015); add a dependency update/CVE-intake note and record audited
dependency SHAs; adopt the shared "structural depth" convention from §5.2 to prevent
recurrence; add fuzz targets (parse, cborDecode, unmarshal, regex compile) under
`ReleaseSafe` to the CI gate.

---

## 7. Residual risk & assumptions

- **Assumptions.** (a) Deployments ship `Debug`/`ReleaseSafe`, so overflow/cast/
  enum/`unreachable` sites are crashes (DoS) rather than silent UB; under
  `ReleaseFast`/`ReleaseSmall` several of these (SEC-0004/0010, QUAL-0001/0003/0011)
  become **memory-corruption / UB** with potentially worse-than-DoS impact. (b) The
  public API may receive hand-built `Value` trees, not only parser output — this is
  what makes the `Value`-taking paths (SEC-0011/0021, QUAL-0027) reachable past the
  256 parser cap. (c) The two git dependencies are trusted at their pinned SHAs;
  their internals were not audited.
- **Not performed (coverage gaps).** No dynamic analysis, fuzzing, or sanitizer runs
  (static review only); the `uri`/`thread_pool` dependency source was not reviewed;
  `schema.zig` (1.7k LOC) and `jsonld.zig` (1.6k LOC) were reviewed for the specific
  classes above but not exhaustively for every keyword/algorithm edge case;
  exploitability of the memory-corruption bugs *beyond* crash/heap-corruption (e.g.
  controlled write primitives) was not assessed.
- **Residual risk after the listed fixes.** Low-to-moderate: the dominant residual is
  algorithmic-complexity DoS on attacker-tunable inputs not enumerated here (e.g.
  pathological schema/JSON-LD/patch shapes) and any depth-bound site missed by a
  per-site (rather than systemic) fix — hence the §5.2 recommendation. No evidence of
  data-exfiltration, auth-bypass, or supply-chain compromise was found; those risk
  classes remain Low for this library in isolation and shift to the **integrator**
  (resolver SSRF, embedding library output in HTML/JS, choosing build mode, bounding
  input size, and not sharing parser state across threads).
- **Evidence-bounded conclusion.** No claim of "secure" is made. Within the reviewed
  scope, the confirmed defects above are the material application-security risks; the
  P0/P1 items should be treated as release-blocking for any service that parses
  untrusted input.

---

*Cross-references:* `SECURITY_GAP_ANALYSIS.md` (SEC-0001..SEC-0021) and
`QUALITY_GAP_ANALYSIS.md` (QUAL-0001..QUAL-0032). Net-new findings from this pass:
**SEC-0016..SEC-0021**.

---

## Cycle-2 addendum — re-review of the cycle-1 remediation (2026-06-11)

**Scope.** Independent defensive re-review of the cycle-1 remediation diff
`284b139..HEAD` (14 commits, +4285/-785 across `src/`), threat model unchanged
(untrusted JSON/CBOR/JSON-LD/JSONPath/schema/pattern/timestamp bytes; Debug/ReleaseSafe
= panic-on-UB-trigger, ReleaseFast = UB). Method: read every changed file's diff +
current state, grep changed lines for risky casts/negations/indexing, and
confirm-or-refute each cycle-1 High fix and each rewrite for **new** vulnerabilities,
with `file:line` code evidence. Special attention (per the rewrite risk surface): the
regex Pike-NFA rewrite, the parser no-escape SIMD fast-path, new input-reachable
integer casts, and depth-limit consistency across every recursive walker.

### Risk-posture delta — improved, materially

Cycle-1 closed the entire SEC-0001..SEC-0021 set (and the QUAL memory-safety
criticals). All **High** items were independently re-confirmed fixed and **not
bypassable** (evidence below). The dominant residual class is no longer
memory-corruption or trivially-triggered DoS — it is two **incomplete-coverage**
recursion/expansion gaps that the rewrites themselves introduced. Net posture:
**HIGH → MEDIUM** for a service feeding untrusted bytes to this library, gated on
closing SEC-0025 (the one new High).

### Cycle-1 High-severity items RE-CONFIRMED fixed (8 of 8)

- **SEC-0001** (CBOR tag depth) — `decodeTagged` increments `self.depth` (defer dec)
  before recursing on **both** the self-describe and generic tag paths (one-shot
  cbor.zig:771-781; streaming :1463); `decodeValue` re-checks `depth > max_depth`
  (:444). No tag path bypasses the cap. **Sound.**
- **SEC-0002** (streaming tokenizer depth) — depth threaded through
  `readValueDepth`/`readArray`/`readObject` + reader twins, checked on every container
  entry; `skipValue` rewritten iterative with a `usize` depth (no u16 overflow); partial
  containers freed via `errdefer`. **Sound.**
- **SEC-0003** (`multipleOf` zero-pad) — `isMultipleOf` uses modular exponentiation
  (`powMod`, O(log exp_diff)); no `page_allocator` append loop sized by `exp_diff`.
  **Sound.**
- **SEC-0004** (i32 exponent overflow) — saturating `*|`/`+|`/saturating-negation +
  checked fractional-digit subtract in both `number.zig` and the streaming
  `parseNumberToken`. **Sound.**
- **SEC-0005** (regex `{n}` cap) — `applyBounded` enforces `max_repeat=1000` on both
  `n` and `m` with overflow-checked `std.math.mul/add` **before** appending. **Sound for
  a single quantifier** — but see SEC-0025: the cap does not bound the *product* of
  nested quantifiers.
- **SEC-0008** (regex O(n·budget)) — `executeMatch` is now a single-pass Pike-NFA with
  one **global** `Budget` decremented on every epsilon-closure expansion
  (regex_ecma262.zig:646, inside the closure `while`) and every per-thread char
  transition (:575); per-PC dedup (`in_list`, :651-652) caps closure work at O(program)
  per position and prevents quadratic thread blow-up; PC always bounds-checked before
  deref (:650). Worst-case work is O(max_steps), independent of input length. The matcher
  indexes input safely (`sp >= input.len` guard at :568). **Sound.**
- **SEC-0017** (JSONPath slice overflow) — both positive- and negative-step loops advance
  via `std.math.add(i64, i, step) catch break`; every `i64→usize` array index is guarded
  by `i >= 0 and i < len`; minInt negation done in i128. **Sound.**
- **SEC-0021** (serialize/clone depth) — `emitValue`, `encode.encodeValue`/
  `encodeJsonValue`, and `unmarshal` clone/free walkers thread depth vs
  `max_serialize_depth`/`max_value_depth` (256) → `error.DepthLimit`. **Sound for the
  buffered paths** — but see SEC-0026: the *streaming* `Encoder.writeValue` sibling was
  missed.

Also re-confirmed sound: SEC-0006/0009 (CBOR bounded alloc + leak-clean errdefer; no
`data.len - pos` underflow), SEC-0007 (time range-validation + closed-form
days-to-date), SEC-0010 (u128/big-int modulus, bounded work), SEC-0011/0012/0013/0014
(jsonpath depth, O(n) leading-zero, reader UTF-8 validation, owned fractional digits),
SEC-0016 (parallel ceiling-division full coverage + `assert(i == len)`, no
uninitialized read), SEC-0018/0019 (JSON-LD `@context` depth + dup-`@id` getOrPut leak
fix + eviction-UAF fix), SEC-0020 (U+2028/2029 always escaped via validating
`decodeScalar` in **both** emitter and encode paths), QUAL-0001/0003 memory-safety
(CBOR NaN/Inf owned lexeme; async owned number bytes). **The parser no-escape SIMD
fast-path is bounds-safe:** `scanStringSIMD` returns `null` or an index strictly
`< slice.len`, so `first_abs < input.len` and every `input[body_start..first_abs]`
slice is in-bounds; `validateStringSpan` preserves the exact reject-set (control
`< 0x20`, `utf8SeqLen` + `pos+seq_len > input.len` bound + `isValidUtf8Seq` rejecting
overlongs/surrogates) before advancing.

### NEW findings (4) — all in the rewrite/coverage surface

| ID | Sev | File:line | Class |
|----|-----|-----------|-------|
| **SEC-0025** | **High** | regex_ecma262.zig:287 | Nested bounded quantifiers multiply at compile time (`(((a{1000}){1000}){1000})` → ~40 GB); `max_repeat` caps each `{n}` but not the product. **Introduced by the cycle-1 alternation/groups rewrite.** |
| **SEC-0026** | Medium | emitter.zig:178 | Streaming `Encoder.writeValue` (public `json.streamingEncoder`) recurses with no depth bound — SEC-0021 fixed only the buffered walkers. **Incomplete cycle-1 fix.** |
| **SEC-0027** | Medium | regex_ecma262.zig:145 | Regex compiler recursive descent (groups) has no depth bound → stack overflow on `(((…)))`. **Introduced by the cycle-1 rewrite** (groups were no-ops at base). |
| **SEC-0028** | Low | schema.zig:1070 | `$ref` depth cap is a bare `return;` (no `addError`) → fail-OPEN validation bypass past `max_ref_depth`. Pre-existing, but contradicts the cycle-1 fail-closed `$ref` claim. |

SEC-0025 is the only release-blocker introduced by the remediation; it is the natural
(and anticipated) hazard of giving the regex engine real group + bounded-repetition
semantics. SEC-0026/0027 are one-line/one-counter fixes that extend the existing depth
convention to the two walkers the cycle-1 work did not reach. SEC-0028 should record an
error on the depth-cap path so `$ref` truncation fails closed like the unresolved-`$ref`
branch. None are memory-corruption; all are bounded-resource / fail-open DoS-class.

**Conclusion.** The cycle-1 remediation is sound: every High is genuinely closed and
none are bypassable. The residual risk is the rewrite's own new recursion/expansion
coverage gaps (SEC-0025..0027) plus one pre-existing fail-open (SEC-0028) — recorded in
`SECURITY_GAP_ANALYSIS.md` for a cycle-3 pass. Net direction: **risk reduced**.

---

## Cycle-3 appsec addendum — 2026-06-11

Independent defensive re-review after **two** remediation cycles. Scope: confirm the
two High regressions (SEC-0022 reader-UAF, SEC-0025 regex compile-bomb) and the rest
of SEC-0022..0028 are genuinely closed and non-bypassable; hunt for any net-new
vulnerability the Cycle-2 diff introduced. Method: read `git diff 80a6aaa..HEAD --
src/*.zig` plus the current state of every changed function; reason about the CBOR
`sliceAliases` free model against arena/page/GPA/FBA layouts; run the full suite under
the leak-checking allocator. Exit 0.

### Risk-posture delta

Net direction after Cycle-2: **risk reduced again, no regressions introduced.** The
two Cycle-1 coverage Highs that Cycle-2 targeted are closed with layered, choke-point
enforcement (not point patches), and the Cycle-2 changes themselves introduce **no**
new memory-corruption, fail-open, or unbounded-resource defect. All of SEC-0001..0028
remain Closed. The library's untrusted-input posture is now defensible for parser,
tokenizer, number model, regex engine, schema validator, CBOR decoder, JSONPath, and
time paths.

### Highs re-confirmed closed (independently, not bypassable)

- **SEC-0022 (reader-path Number.lexeme UAF) — CLOSED.** `parseNumberToken`
  (tokenizer.zig:638-639) now `allocator.dupe`s `lexeme` into a **distinct** owned
  allocation, separate from the `digits` dupe; `freeValue` frees both exactly once
  (`if (n.lexeme.len > 0) free(lexeme); free(digits);`). No surviving alias to the
  reused/`clearRetainingCapacity()`'d `number_buffer`; the value outlives tokenizer
  `deinit`. Two regression tests (own-lexeme + survives-deinit) pass under
  `std.testing.allocator` — a double-free or leak would trip it. No double-free path.
- **SEC-0025 (nested-quantifier compile bomb) — CLOSED, non-bypassable.** The
  `max_program_insts = 100_000` ceiling is enforced **inside `Frag.concat`**
  (regex_ecma262.zig:164), the single choke point every fragment merge funnels
  through, and `applyBounded` routes **each** of its `min` mandatory and `max-min`
  optional copies through `concat` (lines 393, 403). So `(((a{1000}){1000}){1000})` is
  rejected *mid-expansion* (~after 100k transient insts, ~4 MB) before the
  multiplication completes — not after a 40 GB allocation. `compilePattern` carries a
  final belt-and-suspenders guard (line 587). Per-quantifier `{n}`/`{n,m}` accumulation
  is overflow-checked (`std.math.mul/add`) and capped at `max_repeat=1000`. No
  construct (star/plus/optional/alternation/group/bounded) bypasses `concat`.

Also re-confirmed sound: **SEC-0023** (`isMultipleOf` rejects non-decimal
`digits`/divisor up front at number.zig:220; CBOR floats normalized to decimal-only via
`floatToNormalizedValue`), **SEC-0024** (`Token`/tokenizer `line`/`col`/`offset`
widened to `u64`; `@intCast(total_read)` is a no-op widening on 64-bit — no >4 GiB
panic), **SEC-0026** (streaming `Encoder.writeValueDepth` bounded at
`max_serialize_depth=256` → `error.DepthLimit`), **SEC-0027** (regex parser `self.depth`
checked against `max_parse_depth=256` *before* recursing per `(`), **SEC-0028** (`$ref`
depth cap now `addError`s then returns → fail-closed; regression test asserts
`!result.ok`).

### CBOR `sliceAliases` free model — VERDICT: SOUND

The subtlest Cycle-2 change. `freeValue` frees `digits` separately **iff**
`!sliceAliases(digits, lexeme)`. Taxonomy of every CBOR Number producer: unsigned int
(`digits == lexeme`), negative int (`digits == lexeme[1..]`), NaN (`== lexeme`),
+Infinity (`== lexeme`), -Infinity (`== lexeme[1..]`) are all **aliased** (sub-slices of
the one `lexeme` allocation); a **finite float** gets `digits` from
`parseNumber`'s unconditional `a.dupe` — a **distinct** allocation.

`sliceAliases` returns true only on strict byte-range containment
(`inner_start >= outer_start and inner_end <= outer_end`), with a `len == 0` short
circuit. The safety argument is allocator-independent: at `freeValue` time both
`lexeme` and a float's `digits` are **live, distinct** allocations, and any conforming
allocator (arena, page, GPA, FixedBuffer) gives live distinct allocations **disjoint**
byte ranges. A non-empty range can be ⊆ another non-empty range only if they overlap —
forbidden for two live allocations — so a distinct float `digits` can **never** satisfy
containment ⇒ always freed (no leak). Adjacency is explicitly handled: `digits` just
*before* `lexeme` fails `inner_start >= outer_start`; just *after* fails
`inner_end <= outer_end`. The aliased cases are genuine sub-slices ⇒ containment true ⇒
digits free skipped, lexeme freed once (no invalid interior free, no double-free).
Empirically: aliased `-5`/`-0`/`-Infinity`/`23` → true; 100k distinct float-style alloc
pairs → **0** false aliases; full suite green under the leak/double-free-checking
allocator. There is **no** allocator layout where the containment check frees twice or
skips a required free.

### Other Cycle-2 surfaces checked

- **Regex on-stack 16 KiB `FixedBufferAllocator` + heap fallback — no OOB, fails
  closed.** `scratchBytes(n)` exactly accounts for the two `bool` maps + three
  `ensureTotalCapacityPrecise` reservations (`work=2n+2`, `current=n+1`, `next=n+1`);
  the stack FBA is chosen only when `scratchBytes(n) <= 16 KiB`, else `page_allocator`.
  Reservations are taken up front, so no mid-scan realloc on the stack path; any
  over-budget append returns `error.OutOfMemory` (FBA never writes OOB) rather than
  corrupting. Programs near the 100k-inst ceiling exceed 16 KiB and take the heap path.
- **JSON5 `-Infinity` branch — strict-mode-unreachable, no mis-parse, no invalid
  free.** Gated on `self.opts.json5` (parser.zig:621); in strict mode `-` → `parseNumber`
  skips the branch and falls to `InvalidNumber` (`I` is a non-digit), and `+`/`.`/`I`/`N`
  dispatch all require `json5`. Strict-reject test covers `-Infinity`/`Infinity`/`NaN`/
  `+Infinity`/`-NaN`. The static `"Infinity"` `digits` literal is safe: the strict
  parser is **arena**-backed and performs no per-node `allocator.free`, so the `.rodata`
  slice is never individually freed.

### NEW findings: NONE

No net-new vulnerability introduced by the Cycle-2 changes. The next free Gap-ID
remains **SEC-0029** (unused). The domain-pass Cycle-3 verification of SEC-0022..0028 is
**confirmed**, not challenged.

**Conclusion.** CYCLE-3 APPSEC: CLEAN. Both Cycle-2 Highs (SEC-0022, SEC-0025) are
genuinely closed and non-bypassable; SEC-0023/0024/0026/0027/0028 re-confirmed sound;
the CBOR `sliceAliases` free model is verified safe across every allocator layout; no
new findings. Net risk direction after two cycles: **reduced**.

---

## Cycle-4 convergence note — final close-out verification (2026-06-11)

Final defensive convergence check over the close-out diff `21e7b57..HEAD --
src/*.zig` (depth bounds + leak-safe `errdefer` in `patch.zig` and `jsonld.zig`;
`cbor.zig` float helper made infallible). Method: read the diff + current state of
every changed function; trace every public entry that walks an untrusted `Value`;
re-scan the whole `src/` tree for any unbounded self-recursive `Value` walker; run
the full suite under `std.testing.allocator`. `zig build test` exits **0** (the new
depth-bound + leak-clean regression tests in both files run under the
leak/double-free-checking allocator).

**1. patch.zig depth bounds — SOUND, every public entry covered.** New
`max_patch_depth = 256` (matches parser/CBOR/unmarshal). `cloneValue` now delegates
to `cloneValueDepth(…, 0)` and `diffValues` is depth-threaded, both returning
`error.DepthLimit` (added to `PatchError`) past the cap — *before* recursing, so no
stack overflow. Because the public `apply` (clones `doc` first, line 59), `diff`
(line 490), `mergePatch`, and `patchToValue` all funnel through the same
`cloneValue`/`diffValues`, every untrusted-`Value` entry is bounded by the single
choke point. **errdefer is leak-safe with no double-free:** the `.arr`/`.obj`
builders free already-built children (`freeValue`) + the backing buffer on mid-loop
failure; the `.obj` per-iteration `errdefer allocator.free(k)` frees only the
*just-duped, not-yet-appended* key (the appended members are owned by the outer
errdefer), so the failing key is freed exactly once and successful keys exactly once
via `toOwnedSlice`. No interior/double free.

**2. jsonld.zig depth bounds — SOUND.** New `max_node_depth = 256` checked on entry
to `expandInternal` (returns `error.NodeDepthExceeded`) and incremented per
`.arr`/`.obj` level. `expand` is the single pre-step of **every** public transform —
`compact`, `flatten`, `frame` (both document *and* frame), and `toNQuads` all call
`self.expand(...)` first — so the post-expand walkers (`compactInternal`,
`frameInternal`, `generateNodeMap`, the module `cloneValue`) only ever recurse over a
tree whose depth was already capped at 256 before it was built; they cannot be driven
unbounded from untrusted input. The new `.arr`/`.obj` `errdefer`s free already-expanded
children/members + in-progress keys; the non-error "member dropped" branch frees the
dropped key+value explicitly (no leak, no double-free — the scoped append + per-key
errdefer never overlap). Leak-clean tests pass.

**3. cbor.zig infallible helper — SOUND, no dropped cleanup.** `normalizedFloatNumber`
is now `json.Value` (not `!`); its only fallible op (`parseNumber`) is fully caught
into the raw-lexeme fallback, so no error can escape. The removed
`errdefer allocator.free(lexeme)` in `floatToNormalizedValue` is correct: with an
infallible callee there is **no error path** between the `lexeme` dupe and the value
that owns it — `normalizedFloatNumber` unconditionally takes ownership (parseNumber
sets `.lexeme = lexeme`; the fallback embeds it). The NaN/`±Infinity` static-literal
fix and the `sliceAliases` digits-free model (Cycle-3) are untouched and intact.

**4. Whole-tree recursion re-scan — no net-new exposure.** Every self-recursive
`Value`/wire walker reachable from untrusted input is now bounded: parser
(`max_depth`), CBOR decode (SEC-0001 tag depth), streaming `skipValue` (SEC-0002,
iterative), jsonpath (`max_query_depth`), emitter buffered + streaming (SEC-0021/0026,
`max_serialize_depth`), unmarshal clone/free (`max_value_depth`), regex compile
(`max_parse_depth`) + run (`max_program_insts`/`Budget`), and now patch + JSON-LD
node-walk. No remaining unbounded recursion, unbounded attacker-sized allocation,
integer-overflow panic, or memory-corruption reachable from a single untrusted document
that is not already Closed (SEC-0001..0028) or honestly Deferred (PERF, QUAL-0029 inert
loader, GAP-0006 CBOR tag round-trip, regex capture groups).

**Verdict — CYCLE-4 APPSEC: CONVERGED.** Overall risk posture for a service feeding
untrusted bytes to this library after the full four-cycle remediation: **LOW** (down
from the Cycle-1 baseline of HIGH). The close-out code is sound — depth bounds reach
every public entry, return errors rather than panicking, and are leak-safe with no
double-free; the infallible-helper change drops no cleanup. **No new findings.** Next
free Gap-ID remains **SEC-0029** (unused). Remediation complete.
