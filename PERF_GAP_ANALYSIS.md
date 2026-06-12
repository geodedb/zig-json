# Performance Gap Analysis — devnw/zig/json

Deep performance review of the JSON parsing/serialization library. Findings are
evidence-backed against specific `file:line` locations on documented hot paths
(parser, tokenizer, number, emitter, async, parallel). Micro-optimizations with
no measurable impact were excluded.

Reviewed: `src/parser.zig`, `src/tokenizer.zig`, `src/number.zig`, `src/simd.zig`,
`src/emitter.zig`, `src/encode.zig`, `src/unmarshal.zig`, `src/async.zig`,
`src/parallel.zig`, `src/json.zig`.

## Summary

| ID | Severity | Category | File | Title |
|----|----------|----------|------|-------|
| PERF-0001 | P1 | io/algorithmic | parser.zig:82, src/simd.zig | Strict parser never uses the SIMD infrastructure it ships |
| PERF-0002 | P1 | allocation | parser.zig:362 | Every string built byte-by-byte into a growing ArrayList (no bulk copy / no reserve) |
| PERF-0003 | P1 | allocation/memory | parser.zig:723 | A StringHashMap is constructed per object on the arena and never reclaimed |
| PERF-0004 | P1 | allocation/algorithmic | number.zig:68 | Per-number ArrayList + double allocation + O(n²) leading-zero strip |
| PERF-0005 | P2 | allocation | emitter.zig:314 | Stringify output buffer never pre-reserved; string bytes appended one at a time |
| PERF-0006 | P2 | memory | async.zig:219 | Streaming parser retains the entire input forever (consumed prefix never compacted) |
| PERF-0007 | P2 | concurrency | parallel.zig:89 | Chunk rounding drops the tail + reads uninitialized results; pool mutex on every call |
| PERF-0008 | P3 | algorithmic | simd.zig:608 | SIMD "find first" scalarizes the vector; `isMultipleOf` uses page_allocator per call |
| PERF-0009 | P3 | memory | json.zig:87 | `Value`/`Number` (~48 B) copied by value through every array/object element |
| PERF-0010 | P2 | allocation | regex_ecma262.zig:538,605,638 | NFA match() allocates 5 page_allocator scratch buffers per call; anchored patterns re-seed a dead thread every byte |
| PERF-0011 | P3 | algorithmic | parser.zig:444,457,94 | SIMD fast paths re-scan the same span scalar (validate / line-col), making string + whitespace skips multi-pass |
| PERF-0012 | P3 | allocation/algorithmic | cbor.zig:48,60 / number.zig:77 | CBOR finite-float decode now routes every float through `number.parseNumber` — adds a redundant parse pass + 2 extra allocations per float vs. the prior single dupe |
| PERF-0013 | P3 | allocation | tokenizer.zig:614,642,645 | Reader/streaming number decode does 3 allocations per number (throwaway `digits_buf` ArrayList + `lexeme` dupe + `digits` dupe); int case could share one buffer |
| PERF-0014 | P4 | algorithmic | number.zig:219 | `isMultipleOf` adds an O(n) `isDecimalDigits` re-scan of both mantissas on every schema `multipleOf` check |

---

## PERF-0001: Strict parser never uses the SIMD infrastructure it ships

- **Severity:** P1
- **File:** src/parser.zig:82 (`skipWhitespace`), src/parser.zig:362 (`parseStringRaw`); src/simd.zig:211/368 (unused fast paths)
- **Category:** io / algorithmic
- **Status:** Closed (cycle 1)
- **Resolution:** The strict parser now imports `simd.zig` and uses it on both hot
  scan paths. `skipWhitespace` calls `simd.skipWhitespaceSIMD` to vectorize the
  plain-whitespace run (a new `skipPlainWhitespaceSIMD` helper updates line/col
  over the skipped span exactly as the old byte-at-a-time `advance()` did), then
  falls back to the existing scalar logic for JSON5 comments. `parseStringRaw`
  uses `simd.scanStringSIMD` to locate the closing quote / first escape in one
  vectorized scan instead of a per-byte loop (see PERF-0002). Output is
  byte-for-byte identical: a dedicated span validator preserves the original
  control-char (`< 0x20` → InvalidString) and per-sequence UTF-8 rejection.
  Verified with new co-located tests for whitespace/strings spanning the 16-byte
  vector boundary, plus all accept (14) and testdata (34) suites green.
  Bench (ReleaseFast parse-throughput micro-bench, co-located, flag-gated):
  long-string corpus 43.1 → ~64 MB/s; small-object corpus 16.3 → ~24 MB/s;
  the small-whitespace corpus (8-byte runs, below vector width) stayed ~26 MB/s
  (no regression).
- **Evidence:**

```text
  // parser.zig imports — note: no simd.zig
  const std = @import("std");
  const json = @import("json.zig");
  const unicode = @import("unicode.zig");
  const number_mod = @import("number.zig");
  ```

  ```zig
  // parser.zig:82  scalar, byte-at-a-time whitespace skipping
  fn skipWhitespace(self: *Parser) void {
      while (self.peek()) |c| {
          if (c == ' ' or c == '\t' or c == '\n' or c == '\r') { self.advance(); }
          ...
  ```

  `src/simd.zig` exposes `skipWhitespaceSIMD` (line 211), `findStructuralSIMD`
  (285), `scanStringSIMD` (368) and `validateUtf8SIMD` (527). These are re-exported
  in `json.zig:546-555` but **only `json.zig` references them** (grep confirms no
  other module imports `simd.zig`). The default `parse()` entry point
  (`json.zig:171 → parser.parse`) runs entirely on scalar code.

- **Cost:** Whitespace runs, string-body scans, and structural scans are processed
  one byte per loop iteration with per-byte branching and a per-byte `advance()`
  that re-checks for `\n`. On whitespace-heavy / large-string documents this is the
  dominant per-byte cost; the 16-wide SIMD scanners already in the tree would cut
  scan iteration count ~16x.
- **Optimization:** Wire `simd.skipWhitespaceSIMD` into `Parser.skipWhitespace`
  (advance line/col by counting `\n` only in the skipped span, which the SIMD
  `SimdParser.skipWhitespace` at simd.zig:661 already demonstrates), and use
  `simd.scanStringSIMD` in `parseStringRaw` to find the next quote/backslash
  (see PERF-0002). Gate on `simd.simdAvailable()` with the existing scalar tail.
- **Acceptance criteria:** Add a parse-throughput micro-bench (sibling of
  `bench/parallel_bench.zig`) over a whitespace-padded and a long-string corpus;
  expect a measurable bytes/s improvement on the scan-bound inputs and byte-for-byte
  identical `Document` output. `zig build test` stays green.

---

## PERF-0002: Every string built byte-by-byte into a growing ArrayList

- **Severity:** P1
- **File:** src/parser.zig:362-408 (`parseStringRaw`); same shape at tokenizer.zig:275, async.zig:686
- **Category:** allocation
- **Status:** Closed (cycle 1)
- **Resolution:** `parseStringRaw` now fast-paths the common no-escape case to a
  single `self.alloc().dupe(u8, span)` — the closing quote is found with one
  `simd.scanStringSIMD` scan, the span is validated (control/UTF-8), and duped in
  one allocation + one `@memcpy`, with zero per-byte `appendSlice`/`advance`
  calls. The incremental builder is now only entered when an escape is actually
  present, and in that path `ensureTotalCapacity(input.len - body_start)` is
  reserved once up front so the realloc churn is gone; clean runs between escapes
  are bulk-`appendSlice`d via the SIMD scanner rather than byte-by-byte. Observed
  string behavior is unchanged (empty strings, all simple escapes, `\uXXXX`,
  surrogate pairs, multibyte UTF-8 across the vector boundary, and the
  control-char / invalid-UTF-8 / unterminated rejections all covered by new
  co-located tests and the accept/testdata suites). Scope note: `tokenizer.zig`
  and `async.zig` have the same shape but are **out of this task's file scope**
  (parser.zig only) and are left for a follow-up. Bench: long-string corpus
  43.1 → ~64 MB/s (ReleaseFast micro-bench).
- **Evidence:**

  ```zig
  var result: std.ArrayList(u8) = .empty;          // no ensureTotalCapacity
  errdefer result.deinit(self.alloc());
  while (self.peek()) |c| {
      if (c == '"') { self.advance(); return result.toOwnedSlice(self.alloc()); }
      ...
      } else {
          const seq_len = unicode.utf8SeqLen(c) catch { ... };
          ...
          try result.appendSlice(self.alloc(), seq);   // 1 append per char/seq
          for (0..seq_len) |_| self.advance();          // per-byte advance()
      }
  }
  ```

- **Cost:** For a string of L bytes with **no escapes** (the overwhelmingly common
  case), this performs L `appendSlice` calls into a buffer that starts empty and
  grows by doubling → ~log₂L reallocations + copies, plus L `advance()` calls that
  branch on `\n`. The closing quote position is already discoverable in one scan, so
  the entire ArrayList machinery and its allocation are avoidable for unescaped
  strings.
- **Optimization:** Scan to the closing quote first (ideally `simd.scanStringSIMD`).
  If no `\\` and no control byte were seen, `return self.alloc().dupe(u8, span)` —
  a single allocation + single `@memcpy`, zero per-byte appends. Only fall back to
  the incremental builder when an escape is present, and in that path
  `ensureTotalCapacity(span_len)` once up front to remove realloc churn. Apply the
  same change to `tokenizer.zig:275` and `async.zig:686`.
- **Acceptance criteria:** Bench string-heavy parse (e.g. array of 10k 64-byte
  strings); expect allocation count per string to drop from O(log L) reallocs to 1
  and a throughput gain. Existing string/escape/unicode tests
  (`parser.zig:875`, `921`, `928`) stay green.

---

## PERF-0003: A StringHashMap is constructed per object on the arena and never reclaimed

- **Severity:** P1
- **File:** src/parser.zig:723-760 (`parseObject`)
- **Category:** allocation / memory
- **Status:** Closed (cycle 1)
- **Resolution:** `parseObject` no longer builds a `StringHashMap` per object.
  The dedup map is now `?std.StringHashMap(void)`, null by default. When
  `unique_keys` is on (the default), small objects (member count below
  `LINEAR_DEDUP_THRESHOLD = 32`) detect duplicates with an allocation-free linear
  `std.mem.eql` scan over the already-collected `members`. Only when an object
  grows past the threshold is a hash map lazily constructed (seeded from the
  collected keys with `ensureTotalCapacity`/`putAssumeCapacity`) for O(1) lookups
  on the remaining members. The common case — many small objects under default
  options — now allocates **no** per-object dedup table in the document arena,
  eliminating the residue that previously accumulated for the whole document
  lifetime. The original semantics are preserved exactly: duplicate keys are
  rejected with `DuplicateKey` (not last-wins), and `unique_keys = false` skips
  dedup entirely. Verified by new tests: small-object duplicate rejection,
  large-object (50 keys, above threshold) unique acceptance, large-object
  duplicate (key reused after 40 uniques) rejection, and `unique_keys = false`
  allowing duplicates — plus the existing accept/testdata duplicate-key tests.
  Bench: small-object corpus 16.3 → ~24 MB/s (ReleaseFast micro-bench).
- **Evidence:**

  ```zig
  var keys = std.StringHashMap(void).init(self.alloc());   // arena allocator
  defer keys.deinit();
  ...
  if (self.opts.unique_keys) {                              // default = true
      if (keys.contains(key)) { ... }
      try keys.put(key, {});                                // hash + arena alloc
  }
  ```

  `ParseOptions.unique_keys` defaults to `true` (`json.zig:81`), and `self.alloc()`
  is the document arena (`parser.zig:52`).
- **Cost:** For every object with n members on the **default** path: n hash
  computations + n insertions, and the hashmap's backing storage is allocated from
  the arena. `keys.deinit()` on an arena allocator is effectively a no-op, so the
  per-object dedup tables accumulate in the arena for the whole document lifetime —
  memory bloat proportional to the total number of keys, on top of the actual
  `Member` storage. For documents that are mostly small objects, building and
  hashing a map per object costs more than the dedup it provides.
- **Optimization:** (1) Only construct the map when `opts.unique_keys` is true.
  (2) For small objects (n below a threshold, e.g. ≤ 32) detect duplicates with a
  linear `std.mem.eql` scan over the already-collected `members` — no allocation,
  faster for small n. (3) If a map is still wanted for large objects, build it with
  a scratch/`ArenaAllocator.reset` scope so it is reclaimed after the object closes
  rather than persisting in the document arena.
- **Acceptance criteria:** Bench parse of a document of many small objects with
  default options; expect lower peak RSS (no per-object map residue in the arena)
  and higher throughput. `unique_keys` duplicate-rejection tests still pass.

---

## PERF-0004: Per-number ArrayList + double allocation + O(n²) leading-zero strip

- **Severity:** P1
- **File:** src/number.zig:68-104 (`parseNumber`); caller double-alloc at parser.zig:625-627
- **Category:** allocation / algorithmic
- **Status:** Closed (cycle 1)
- **Resolution:** The O(n²) `orderedRemove(0)` leading-zero strip is eliminated —
  leading/trailing zeros are now handled by advancing a `start` index and
  retreating an `end` index (O(n)), then the normalized slice is duped once.
  Verified by `parse number - thousands of leading zeros normalize correctly`
  (5000 leading zeros) staying linear and all existing number tests green.
  Best-effort allocation note: `parseNumber` still uses an intermediate
  `ArrayList` for the digit buffer (two allocations), so the parser.zig
  double-alloc / integer-aliasing reduction (lines 186-191) is **deferred** —
  the mandatory O(n²) fix is done; the alloc-count reduction is a follow-up and
  touches parser.zig, which is outside this task's file scope.
- **Evidence:**

  ```zig
  // number.zig — builds digits one char at a time, no reserve
  var digits_buf: std.ArrayList(u8) = .empty;
  for (lexeme[int_start..int_end]) |c| { try digits_buf.append(a, c); }
  if (...'.') { for (lexeme[int_end + 1 ..][0..frac_digits]) |c| try digits_buf.append(a, c); }
  // strip leading zeros — orderedRemove(0) shifts the whole buffer each time
  while (digits_buf.items.len > 1 and digits_buf.items[0] == '0') {
      _ = digits_buf.orderedRemove(0);                     // O(len) per removal
  }
  ```

  ```zig
  // parser.zig:625 — lexeme already duped, then parseNumber allocates digits again
  const lexeme_copy = try self.alloc().dupe(u8, lexeme);
  const num = number_mod.parseNumber(lexeme_copy, self.alloc()) catch ...;
  ```

- **Cost:** Two heap allocations per numeric token (the `lexeme` dupe + the
  `digits` `toOwnedSlice`), plus per-digit `append`. `orderedRemove(0)` is O(len)
  and is run in a loop, so stripping k leading zeros from a d-digit value is O(k·d)
  — quadratic for values such as `0.0000001` (digits `00000001`). On
  number-dense payloads (telemetry, matrices) this allocation churn dominates.
- **Optimization:** Compute `int_start/int_end`, `frac` bounds and the leading-zero
  offset by index first, then do a **single** `alloc(digit_count)` + `@memcpy`
  (or two memcpys for int+frac). Strip leading zeros by advancing the start index
  (O(1)) instead of `orderedRemove`. For the common pure-integer case, `digits` can
  alias the relevant sub-slice of `lexeme_copy` and skip the second allocation
  entirely.
- **Acceptance criteria:** Bench parse of a large numeric array; expect allocations
  per number to drop from 2 to 1 (0 extra for integers) and leading-zero handling to
  become linear. `number.zig` unit tests (lines 213-290) stay green.

---

## PERF-0005: Stringify output buffer never pre-reserved; bytes appended one at a time

- **Severity:** P2
- **File:** src/emitter.zig:314-319 (`stringify`), 378-451 (`emitString`)
- **Category:** allocation
- **Status:** Closed (cycle 1)
- **Resolution:** `stringify` and `debugJson` now seed the output buffer with `ensureTotalCapacity` from a bounded structural size estimate (`estimateSize`, depth-capped so the estimate pass itself cannot overflow), eliminating the log2(N) doubling reallocations from empty. In `emitString`, runs of ordinary characters (no escape needed) are now scanned and `appendSlice`d in one bulk copy instead of one `append` per byte. Behavior is unchanged (a new test stringifies a 5000-byte ASCII string and verifies byte-exact output); the existing emitter tests stay green.
- **Evidence:**

  ```zig
  pub fn stringify(a: std.mem.Allocator, v: Value) ![]u8 {
      var buf: std.ArrayList(u8) = .empty;     // no ensureTotalCapacity
      try emitValue(a, &buf, v, false);
      return buf.toOwnedSlice(a);
  }
  ```

  ```zig
  // emitString: normal characters appended individually
  } else { try buf.append(a, c); i += 1; }
  ```

- **Cost:** The output buffer grows by doubling from empty → ~log₂N reallocations +
  copies for an N-byte result. In `emitString`, every ordinary (non-escaped)
  character is a separate `buf.append`, so a clean ASCII string of length L is L
  append calls instead of one bulk copy.
- **Optimization:** Seed `buf` with `ensureTotalCapacity` using a size estimate
  (e.g. a structural pre-count or a small multiple of input size). In `emitString`,
  advance over a run of characters that need no escaping and `appendSlice` the run
  once (the same scan can reuse the SIMD string scanner).
- **Acceptance criteria:** Bench stringify of a large value tree; expect fewer
  reallocations (measure via a counting allocator) and higher MB/s. Emitter tests
  (emitter.zig:462-609) stay green.

---

## PERF-0006: Streaming parser retains the entire input forever

- **Severity:** P2
- **File:** src/async.zig:132 (`input: std.ArrayList(u8)`), 219 (`feed`), 819 (`parseNumber` lexeme aliasing)
- **Category:** memory
- **Status:** Partially closed (cycle 1): dangling fixed; prefix compaction deferred
- **Resolution:** The dangling/use-after-free part is closed — `parseNumber` now dupes the number lexeme/digits into owned memory (see QUAL-0003), so emitted number Values survive subsequent `addInput` reallocs and parser `deinit` and no longer alias `self.input`. The full streaming-input compaction (reclaiming the consumed prefix so peak memory tracks the active window rather than O(total bytes fed)) is a larger change and is **deferred to a follow-up**: `self.input` still grows monotonically and `self.pos` only advances. Now that values are owned, periodic `replaceRange(0, self.pos, &.{})` (or a ring buffer) at a safe boundary is safe to add later.
- **Evidence:**

  ```zig
  input: std.ArrayList(u8),
  ...
  try self.input.appendSlice(self.allocator, data);   // every fed chunk appended
  ```

  ```zig
  // parseNumber returns slices that point INTO the growing input buffer
  const lexeme = self.input.items[start..self.pos];
  return .{ .num = .{ .lexeme = lexeme, .digits = lexeme, ... } };
  ```

- **Cost:** A parser marketed as streaming accumulates the full document in
  `self.input` and never drops the already-consumed prefix (`self.pos` only moves
  forward). Peak memory is O(total bytes fed), defeating the streaming use case, and
  `appendSlice` copies every fed chunk with doubling growth. Separately, because
  `parseNumber` returns slices aliasing `input.items`, a later `feed()` that reallocs
  the buffer leaves previously emitted number lexemes/digits dangling — a latent
  use-after-free, not just a perf issue.
- **Optimization:** Periodically compact the buffer at a safe boundary
  (e.g. `replaceRange(0, self.pos, &.{})` or a ring buffer) once values that
  reference the prefix have been duped out; and dupe number lexemes/digits like
  strings are duped so consumed input can be released. This bounds memory to the
  in-flight window instead of the whole stream.
- **Acceptance criteria:** Feed a multi-MB document in small chunks; assert peak
  retained bytes stays near the active window rather than total size, and that
  number values survive subsequent `feed()` calls. Async tests stay green.

---

## PERF-0007: Chunk rounding drops the tail + reads uninitialized results; pool mutex on every call

- **Severity:** P2
- **File:** src/parallel.zig:89-133 (`parallelProcessLines`), mirrored at 193 / 262; 19-27 (`getPool`)
- **Category:** concurrency
- **Status:** Closed (cycle 1)
- **Resolution:** Correctness part closed. `chunk_size` is now `@max(THRESHOLD, (len + MAX_CHUNKS - 1) / MAX_CHUNKS)` (ceil) and the final chunk extends to `len` in all three functions, so the 64 chunks always cover the full input — the truncated-tail drop and the uninitialized `results` read are eliminated (see SEC-0016 for the shared regression tests; full-coverage `std.debug.assert(i == len)` added). The per-call pool **mutex micro-optimization is DEFERRED**: `getPool` still takes `pool_mutex` on every call. It was left as-is to keep this change minimal and avoid introducing an atomic double-checked-init under the untrusted-input remediation scope; the lock is uncontended on the fast path and only guards lazy one-time init. Recommend a follow-up (atomic pointer fast-path) tracked separately.
- **Evidence:**

  ```zig
  const chunk_size = @max(THRESHOLD, lines.len / MAX_CHUNKS);
  var n: usize = 0; var i: usize = 0;
  while (i < lines.len and n < MAX_CHUNKS) {           // stops at n == 64
      const end = @min(i + chunk_size, lines.len);
      chunks[n] = .{ .lines = lines[i..end], ... };
      n += 1; i = end;
  }
  ...
  var success_count: usize = 0;
  for (results) |r| { if (r.success) success_count += 1; } // reads every slot
  ```

  ```zig
  pub fn getPool() *tp.ThreadPool {
      pool_mutex.lock(); defer pool_mutex.unlock();       // every call, even when init
      if (global_pool == null) { ... }
      return &global_pool.?;
  }
  ```

- **Cost:** When `lines.len / MAX_CHUNKS` truncates (e.g. `lines.len = 1025` →
  `chunk_size = 16`), 64 chunks cover only 1024 lines; the loop exits on
  `n == MAX_CHUNKS` leaving the tail **unprocessed**, and the final tally loop reads
  `results[1024]` which was never written (uninitialized read + silently dropped
  work). Same rounding in `parallelArrayProcess`/`parallelSum`. Separately,
  `getPool()` takes a global mutex on **every** parallel call even after the pool
  exists, serializing concurrent submitters at the entry point.
- **Optimization:** Compute `chunk_size = (len + MAX_CHUNKS - 1) / MAX_CHUNKS`
  (ceil, floored at THRESHOLD) so n chunks always cover all elements, or process any
  remainder in the final chunk. For `getPool`, use double-checked init: read an
  atomic `global_pool` pointer on the fast path and only take the mutex when null.
- **Acceptance criteria:** Add a test with `len` not divisible by `MAX_CHUNKS·THRESHOLD`
  asserting every result slot is written and counts match the sequential path; expect
  no behavioral change otherwise. `zig build bench-parallel` still runs.

---

## PERF-0008: SIMD "find first" scalarizes the vector; isMultipleOf allocates per call

- **Severity:** P3
- **File:** src/simd.zig:608-624 (`findFirstZero`/`findFirstNonZero`); src/number.zig:183-191 (`isMultipleOf`)
- **Category:** algorithmic
- **Status:** Deferred (cycle 3)
- **Disposition rationale:** The allocation concern is already resolved on the hot
  path. `isMultipleOf`'s common path (number.zig:233-244) is a **u64 fast path** using
  u128 intermediates and `powMod` — purely arithmetic, **zero allocation** — taken
  whenever the divisor fits in u64 (the overwhelmingly common schema `multipleOf`
  case). `std.heap.page_allocator` now appears ONLY in `bigIntMultipleOf`
  (number.zig:270), the rare `>u64`-divisor big-integer fallback, where every
  `std.math.big.int.Managed` is paired with a `defer …deinit()` (proper cleanup, no
  leak). The SIMD "find first" scalarization (`findFirstZero`/`findFirstNonZero`)
  remains a `@ctz`-style micro-optimization with low real-world value and is not on a
  measured-dominant path; reworking it risks the SIMD scanners for marginal gain.
  Deferred: common path is alloc-free, the page_allocator use is a bounded rare
  fallback with cleanup, and the SIMD micro-opt is low-value. (Hot path unchanged.)
- **Evidence:**

  ```zig
  fn findFirstZero(vec: SimdVec) usize {
      const arr: [VECTOR_SIZE]u8 = vec;
      for (arr, 0..) |b, i| { if (b == 0) return i; }     // scalar loop over 16 lanes
      return VECTOR_SIZE;
  }
  ```

  ```zig
  // number.zig isMultipleOf: page_allocator for a tiny temporary
  var n_int: std.ArrayList(u8) = .empty;
  defer n_int.deinit(std.heap.page_allocator);
  n_int.appendSlice(std.heap.page_allocator, n.digits) catch return false;
  ```

- **Cost:** Each SIMD scanner converts the comparison result back to an array and
  walks it byte-by-byte to locate the first match, discarding much of the SIMD
  benefit per block. `isMultipleOf` calls `std.heap.page_allocator` (a mmap-backed
  syscall) for a small scratch buffer on every schema `multipleOf` check, and
  `stringToU64` (line 205) silently overflows for divisors > ~20 digits.
- **Optimization:** Build a `@Vector(N, bool)` predicate, `@bitCast` it to an
  integer, and use `@ctz`/`@clz` to get the first index in one instruction. Give
  `isMultipleOf` a caller-supplied or fixed-buffer allocator (`std.heap.FixedBufferAllocator`
  / stack array) instead of `page_allocator`.
- **Acceptance criteria:** Micro-bench the scanners on a 1 MB buffer; expect lower
  cycles/byte. Schema `multipleOf` tests unaffected.

---

## PERF-0009: `Value`/`Number` (~48 B) copied by value through every array/object element

- **Severity:** P3
- **File:** src/json.zig:87-124 (`Number`, `Value`); copied at parser.zig:676, 772; tokenizer.zig:614, 653
- **Category:** memory
- **Status:** Deferred (cycle 1)
- **Resolution (deferred):** Closing this requires changing the layout of
  `Number`/`Value` in **src/json.zig** (e.g. boxing `num: *Number`), which (a) is
  outside the parser-only file scope of this task and (b) changes the **public
  `Value` union API** and every consumer (emitter, unmarshal, schema, tokenizer).
  Per the task's correctness-and-stability constraint ("only address if it does
  NOT change the public Value API … otherwise mark Deferred"), this is deferred
  to a dedicated cross-module change with full consumer updates and a
  before/after `@sizeOf(Value)` + copy-volume benchmark. The three P1 hot-path
  findings (PERF-0001/0002/0003) deliver the bulk of the parser win without
  touching the public type layout.
- **Evidence:**

  ```zig
  pub const Number = struct { lexeme: []const u8, sign: i8, digits: []const u8, exp10: i32 };
  pub const Value = union(enum) { null, bool: bool, num: Number, str: []const u8, arr: []Value, obj: []Member };
  ```

  `Number` is ~40 bytes (two 16-byte slices + i8 + i32 with padding); the `Value`
  union is therefore ~48 bytes including the tag, even though most values are
  null/bool/str.
- **Cost:** Every `items.append(val)` and `members.append(.{...})` copies ~48 bytes
  by value, and `toOwnedSlice` realloc moves copy the same. Arrays/objects of
  primitives carry 6x the payload of a pointer-sized element, increasing memcpy
  volume and cache pressure on large trees.
- **Optimization:** Consider boxing the rare large variant — store `num: *Number`
  (numbers are already arena-allocated) so the union shrinks toward 24 bytes
  (slice + tag), or split `Number` so the hot fields fit inline. Measure before
  committing; this changes the public `Value` layout.
- **Acceptance criteria:** Compare `@sizeOf(Value)` before/after and bench parse of
  a large primitive-heavy array for reduced copy volume; all consumers updated and
  tests green.

---

## PERF-0010: NFA `match()` allocates page_allocator scratch per call; anchored patterns re-seed a dead thread every byte

- **Severity:** P2
- **File:** src/regex_ecma262.zig:537-552 (`executeMatch` scratch alloc), :605 (per-position re-seed), :638-641 (`addState` work-list append)
- **Category:** allocation / algorithmic
- **Status:** Closed (cycle 2)
- **Resolution:** (1) `executeMatch` now draws all scratch from an on-stack
  `FixedBufferAllocator` (`scratch_stack_bytes = 16 KiB`) whenever the program's
  worst-case scratch fits, falling back to `page_allocator` only for large
  programs; the three work lists are reserved once to their provable upper
  bounds (`ensureTotalCapacityPrecise`), so the matcher performs **zero** heap
  allocations and never reallocates mid-scan for the common short-pattern schema
  hot path. `addState` takes the allocator as a parameter instead of
  hard-coding `std.heap.page_allocator`. (2) When `compiled.instructions[0]` is
  an `anchor_start`, the per-byte start re-seed is skipped (`anchored` flag) —
  for a `^…`-anchored pattern that re-seeded thread always dies at the
  `anchor_start` guard (`sp != 0`), so skipping it is behavior-preserving while
  eliminating O(n) dead-thread epsilon closures and their budget spends.
  Correctness is pinned by `regex behavior preserved after scratch/reseed
  changes (PERF-0010)` (anchored, unanchored, alternation, grouped, quantified,
  start/end-anchored, and empty-pattern cases all match/reject exactly as
  before); the SEC-0008 global-budget test was retargeted to an unanchored
  pattern (`zzzzz`), which is the case that actually exercises multiple start
  threads, and still asserts `error.RegexLimit`. Full regex/schema suites stay
  green.
- **Context — what the rewrite fixed:** The cycle-1 rewrite is a net win: the old
  engine called `runNFA` once per start offset (`for (0..input.len+1)`), allocating
  all 5 scratch buffers from `page_allocator` **inside each call** — O(n)
  mmap-backed allocations and up to `(n+1)·max_steps` total work per `match()`.
  The new single-pass `executeMatch` allocates the scratch **once** and bounds work
  with one global `Budget`. That part is a genuine improvement, not a regression.
- **Residual finding:** Two costs survive on the now-hotter single entry point, and
  `match()` is the schema hot path (called once per validated string and once per
  object key — `schema.zig:1192,1335,1356`):
  1. **page_allocator per match.** `executeMatch` still pulls every scratch buffer
     from `std.heap.page_allocator`:

     ```zig
     const a = std.heap.page_allocator;          // regex_ecma262.zig:538
     var work: std.ArrayList(u32) = .empty;      // grows via page_allocator
     var in_current = try a.alloc(bool, n_insts);// mmap syscall
     var in_next = try a.alloc(bool, n_insts);   // mmap syscall
     var current/next: std.ArrayList(u32) ...    // grow via page_allocator
     ```

     and `addState` appends the work-list through the same allocator on every
     epsilon expansion (`regex_ecma262.zig:638-641,657-674`). A document that
     validates N strings against a `pattern`/`patternProperties` schema pays ~5
     `page_allocator` round-trips × N — a fixed per-call tax that is now the
     dominant cost for small inputs (the common JSON-Schema case: short keys,
     small patterns).
  2. **Anchored patterns re-seed a dead start thread every byte.** To support
     unanchored matching, the loop unconditionally seeds a fresh start thread at
     each position (`regex_ecma262.zig:605`,
     `try addState(..., 0, sp + 1, ...)`). For the overwhelmingly common
     `^...$`-anchored schema pattern, that start thread enters `addState`, hits the
     `anchor_start` guard with `sp != 0`, and dies — but still costs an
     epsilon-closure call and a `budget.spend()` **per input byte** (n wasted
     closure expansions per match).
- **Cost:** Per `match()`: ~2 `alloc` + ~3 ArrayList growth allocations against a
  page allocator (each a syscall-class cost), independent of how small the input or
  pattern is; plus, for anchored patterns, O(n) dead start-thread closures. On a
  validation-heavy payload (many short keys/strings) this fixed allocation cost can
  dominate the actual matching work.
- **Optimization:** (1) Thread a caller-supplied allocator (or a reusable per-`Regex`
  / per-validation-context scratch arena) into `executeMatch`/`addState` instead of
  hard-coding `std.heap.page_allocator`; the four index buffers and two bool maps
  can be sized once (`n_insts`) and reused across `match()` calls since `Regex` is
  compiled once and matched many times. A `FixedBufferAllocator` over a stack/`Regex`
  buffer removes the syscalls entirely for typical instruction counts. (2) Skip the
  per-position start re-seed when `compiled.instructions[0].op == .anchor_start`
  (only seed at `sp == 0`), eliminating the O(n) dead-thread work for anchored
  patterns.
- **How to verify:** Micro-bench `re.match` in a loop (e.g. validate 100k short
  strings against `^[a-z]+$`) under a counting allocator; expect allocations/match
  to drop from ~5 to 0 with a reused scratch arena, and a throughput gain on the
  anchored corpus once the dead re-seed is removed. Existing regex tests
  (regex_ecma262.zig:749+) stay green.
- **Confidence:** `confidence::confirmed` for the page_allocator-per-call cost and
  the anchored re-seed (both read directly at the cited lines; `match` → `executeMatch`
  is the only path, and schema calls it per element). `confidence::suspected` for the
  net magnitude (needs the micro-bench above to size the win).

---

## PERF-0011: SIMD fast paths re-scan the same span scalar (validate / line-col), making string + whitespace skips multi-pass

- **Severity:** P3
- **File:** src/parser.zig:444-460 (`parseStringRaw` no-escape fast path + `validateStringSpan`), :94-110 (`skipPlainWhitespaceSIMD`)
- **Category:** algorithmic
- **Status:** Closed (cycle 2) — string-validate ASCII fast-skip applied; whitespace line/col rewrite deferred (see Resolution).
- **Resolution (cycle 2):** Applied the optimization's recommendation (1) — an ASCII
  fast-skip in `validateStringSpan` (`src/parser.zig`). For a byte in `[0x20, 0x7F]`
  (`c < 0x80`) the function now does `col += 1; pos += 1` in a tight loop and skips the
  per-byte `unicode.utf8SeqLen` + `unicode.isValidUtf8Seq` calls, dropping to full UTF-8
  validation only for multibyte lead bytes (`c >= 0x80`) — mirroring the tokenizer's
  `c >= 0x80` gate. This is provably **behavior-preserving**: for any `c < 0x80`,
  `utf8SeqLen` returns 1 and `isValidUtf8Seq` of the single byte always succeeds, so the
  span is accepted/rejected at exactly the same byte and `col` advances identically. The
  full suite confirms no behavioral change: `zig build test` (451 pass / 1 skip),
  `test-accept` (14/14), `test-data` (34/34) all green; the existing string/UTF-8
  rejection, multibyte-spanning-vector-boundary, control-char, and line/col tests
  (`parser.zig` `test "parse string with multibyte utf8 spanning vector boundary"`,
  `test "reject invalid utf8 …"`, `test "reject unescaped control char …"`,
  `test "string line/col tracking …"`) stay green before and after. The removed
  redundancy: pure-ASCII no-escape string bodies (the common case) no longer pay two
  function calls per byte in the validate pass.
  **Deferred — recommendation (2) (whitespace line/col `@popCount`):** Not applied. The
  `skipPlainWhitespaceSIMD` re-walk (`parser.zig`) is a correctness-critical loop that
  computes both the newline count **and** the post-last-newline column. A popcount-based
  newline count alone does not yield the column, so an equivalent rewrite must still
  locate the last `\n` and measure the trailing run — a non-trivial change with real
  off-by-one risk in `line`/`col`, which feed error positions exercised by
  `test-accept`/`test-data`. Per the cycle-2 correctness-first mandate (do **not** change
  any parse result, line/col, or error position), the marginal P3 whitespace win does not
  justify that risk; deferred. A new co-located test
  `test "whitespace SIMD skip preserves line/col (PERF-0011 correctness)"` was added to pin
  the current line/col behavior so any future whitespace optimization is guarded.
- **Context — what the rewrite fixed:** The no-escape string fast path is a real win
  on allocation: it replaces the old per-byte `appendSlice` + per-byte `advance()`
  into a doubling ArrayList (≈log₂L reallocs) with a single `dupe` + `@memcpy`. That
  closure (PERF-0002) is sound.
- **Residual finding:** The fast path now makes **three passes** over every
  no-escape string body where the old code made one:

  ```zig
  const first = simd.scanStringSIMD(self.input[self.pos..]); // pass 1: SIMD scan to quote
  ...
  if (!first.is_escape) {
      try self.validateStringSpan(first_abs);                // pass 2: SCALAR per-byte revalidate
      self.advance();
      return try self.alloc().dupe(u8, self.input[body_start..first_abs]); // pass 3: @memcpy
  }
  ```

  `validateStringSpan` (parser.zig:405-430) walks the span byte-by-byte calling
  `unicode.utf8SeqLen` + `unicode.isValidUtf8Seq` and bumping `col` per codepoint —
  it does **not** use SIMD and does **not** fast-skip ASCII runs. The old single-pass
  loop (284b139) folded validation, the `appendSlice`, and the advance into one walk.
  So the SIMD scan added in cycle-1 is a *redundant extra pass*: the validate pass
  alone already touches every byte and could itself find the quote. For pure-ASCII
  strings (the common case) pass 2 dominates and is fully scalar, so the net per-byte
  work is *scan(SIMD) + validate(scalar)* rather than the single scalar walk before.

  The same double-pass exists for whitespace: `skipPlainWhitespaceSIMD`
  (parser.zig:94-110) finds the run end with `simd.skipWhitespaceSIMD` (pass 1) then
  loops the **same span** scalar byte-by-byte to update line/col (pass 2,
  lines 100-108). On whitespace-heavy input this re-walk partially negates the SIMD
  skip.

- **Cost:** For an L-byte no-escape string: one SIMD scan + one scalar
  validate-walk + one memcpy = ~3L byte-touches vs. ~1L (+ append overhead) before.
  The allocation win (1 dupe vs. log₂L reallocs) likely keeps it net-positive on
  large strings, but on short ASCII strings the extra SIMD scan pass is pure overhead
  with no offsetting realloc to save. Whitespace skip: ~2× the byte-touches of a pure
  scalar skip.
- **Optimization:** (1) Fold validation into the scan: have a single SIMD pass detect
  the closing quote **and** any byte `< 0x20` / high-bit set, only dropping to scalar
  UTF-8 validation for the multibyte sub-runs actually present (mirror the tokenizer,
  which already gates UTF-8 work behind `c >= 0x80` at tokenizer.zig:297 and treats
  ASCII as a fast bulk append). This removes the dedicated scalar `validateStringSpan`
  pass for ASCII bodies. (2) For whitespace line/col, count `\n` over the skipped span
  with `@popCount` of a SIMD equality mask (or skip the per-byte loop entirely when the
  span contains no `\n`, which `skipWhitespaceSIMD` can report) instead of re-walking
  byte-by-byte.
- **How to verify:** Parse-throughput micro-bench (the co-located bench referenced by
  PERF-0001) on (a) a long pure-ASCII no-escape string corpus and (b) a
  whitespace-padded corpus; instrument byte-touch count or compare cycles/byte. Expect
  the single-pass validate+scan variant to beat the current 3-pass on the ASCII corpus
  and the popcount line-col variant to beat the re-walk on the whitespace corpus.
  String/UTF-8 rejection tests (parser.zig:1090-1145) stay green.
- **Confidence:** `confidence::confirmed` that the fast path is multi-pass and
  `validateStringSpan`/the line-col loop are scalar per-byte (read at the cited
  lines; old single-pass loop confirmed at 284b139). `confidence::suspected` that
  the extra pass is a *net* slowdown — it is only clearly negative on short strings;
  on long strings the dupe-vs-reallocs win likely dominates. Needs the micro-bench to
  confirm sign and magnitude.

---

## PERF-0012: CBOR finite-float decode now re-parses through `number.parseNumber` (extra pass + 2 allocations per float)

- **Severity:** P3
- **File:** src/cbor.zig:48 (`floatToNormalizedValue` → `normalizedFloatNumber`),
  :60 (`number_mod.parseNumber(lexeme, allocator)`); src/number.zig:77-117
  (intermediate `digits_buf` ArrayList + final dupe)
- **Category:** allocation / algorithmic
- **Status:** Deferred (cycle 3)
- **Resolution (cycle 3 — Deferred with rationale):** No code change. These extra
  allocations are the deliberate, correctness-preserving cost of the SEC-0023 (CBOR
  float normalization) safety fix: routing every finite float through
  `number.parseNumber` is what guarantees `.digits` is decimal-only so downstream
  numeric keywords (notably schema `multipleOf` → `number.isMultipleOf`) never
  underflow on a `.`/`e`/`N`/`I` byte. Reducing it requires eliminating the
  intermediate normalization buffer (tracked under the already-deferred PERF-0004)
  or re-aliasing the lexeme/digits (the SEC-0022 use-after-free hazard class). The
  cost is ≤2 small allocations per float and is only material for float-dense
  workloads — an acceptable trade for memory safety and `multipleOf` correctness.
  Not Closed (no code change); revisit alongside PERF-0004.
- **Context — why the change landed:** SEC-0023 routed all CBOR floats through a
  shared `floatToNormalizedValue` so `.digits` is decimal-only (NaN/Inf/`.`/`e`
  no longer reach `isMultipleOf`'s `(c - '0')` loop). That correctness fix is
  sound and necessary; the cost below is the *perf side effect* of how it was
  implemented (a full re-parse), not an argument to revert it.
- **Evidence:**

  ```zig
  // cbor.zig:33-48  floatToNormalizedValue (finite path)
  var buf: [32]u8 = undefined;
  const formatted = std.fmt.bufPrint(&buf, "{d}", .{f64_val}) catch ...;
  const lexeme = try allocator.dupe(u8, formatted);     // alloc #1 (kept)
  return normalizedFloatNumber(allocator, lexeme);
  // cbor.zig:60
  const n = number_mod.parseNumber(lexeme, allocator) catch { ... };
  ```

  `number.parseNumber` (number.zig:77-117) then **re-scans** the freshly
  formatted decimal it was just handed, builds a `digits_buf` ArrayList one
  `append` per digit (alloc #2, grows by doubling), and `dupe`s the normalized
  mantissa into a final `digits` slice (alloc #3). The pre-cycle-2 code did a
  single `dupe` and aliased `digits` into `lexeme` (1 alloc, 0 extra passes).
- **Cost:** Per **finite** CBOR float (half/single/double, in-memory
  `Decoder.floatToValue` at cbor.zig:882 and `StreamingDecoder` at
  cbor.zig:1531/1536/1541): one `bufPrint` + **3 allocations** + one redundant
  parse pass over the formatted string, vs. `bufPrint` + **1 allocation** + 0
  parse before. `floatToValue` is called per array/map element
  (cbor.zig:713/736 `decodeValue` → `floatToValue`), so a float-dense CBOR
  payload (sensor telemetry, ML tensors, time-series) pays this per element —
  the dominant per-float cost for small floats is now the two added allocations
  and the second scan, not the IEEE decode. NaN/Infinity are unaffected (they
  short-circuit before `parseNumber`).
- **Root cause:** Normalization was bolted on by re-parsing the already-parsed
  decimal rather than computing the decimal-only mantissa + `exp10` inline from
  the `bufPrint` output. `bufPrint("{d}")` already emits a clean
  `[-]int[.frac][e±exp]` form whose mantissa bounds are trivially scannable in
  place — no ArrayList and no second `dupe` are needed.
- **Optimization:** Inline the digit-only normalization in
  `normalizedFloatNumber` over the `formatted` buffer (locate int/frac/exp
  spans, fold scale into `exp10`, strip leading/trailing zeros by index) and do
  a **single** `dupe` of the contiguous mantissa — or, for the common
  no-fraction-no-exponent case (e.g. `4`, `100`), alias `digits` into the
  `lexeme` allocation exactly as integers/NaN/Inf already do (the
  `sliceAliases` check at cbor.zig:110 and the `n.lexeme.ptr != n.digits.ptr`
  guards at encode.zig:33,1962 already support a shared allocation). That drops
  the per-float cost back to ~1 alloc + 0 redundant passes while keeping the
  decimal-only `.digits` guarantee SEC-0023 needs.
- **How to verify:** Micro-bench `decode` of a CBOR array of 100k doubles under a
  counting allocator; expect allocations/float to drop from 3 to ~1 and a
  throughput gain. Add a no-fraction case (`4.0`) and assert
  `n.lexeme.ptr == n.digits.ptr` once aliasing is restored. SEC-0023 tests
  (cbor.zig:2120-2195) and `isMultipleOf` decimal-only guarantee stay green.
- **Confidence:** `confidence::confirmed` for the extra pass + 2 added
  allocations (read directly at cbor.zig:48,60 and number.zig:77-117; the
  pre-cycle-2 single-dupe shape is in the same diff hunk).
  `confidence::suspected` for the net magnitude (needs the counting-allocator
  micro-bench to size the win and confirm float-dense CBOR is a real workload).

---

## PERF-0013: Reader/streaming number decode does 3 allocations per number (throwaway `digits_buf` + lexeme dupe + digits dupe)

- **Severity:** P3
- **File:** src/tokenizer.zig:614 (`digits_buf` ArrayList), :642 (`owned_lexeme`
  dupe, SEC-0022), :645 (`digits` dupe); callers `readValueDepth`
  (tokenizer.zig:507) and `readValueFromReaderDepth` (tokenizer.zig:1537)
- **Category:** allocation
- **Status:** Deferred (cycle 3)
- **Resolution (cycle 3 — Deferred with rationale):** No code change. The per-number
  `lexeme` dupe is the deliberate, correctness-preserving cost of the SEC-0022
  (reader number use-after-free) fix: on the reader path `token.bytes` aliased
  `number_buffer`, which the next number's `clearRetainingCapacity()` overwrote and
  `deinit` freed — owning the lexeme is what removes that hazard. Collapsing the
  three allocations (throwaway `digits_buf` + lexeme dupe + digits dupe) back into a
  shared buffer would re-introduce the SEC-0022 aliasing hazard class, and the
  intermediate-buffer elimination is already tracked under the deferred PERF-0004.
  The cost is a bounded handful of small allocations per number, only material for
  number-dense workloads — an acceptable trade for memory safety. Not Closed (no
  code change); revisit alongside PERF-0004.
- **Context — why the lexeme dupe landed:** SEC-0022 fixed a real
  use-after-free: on the reader path `token.bytes` aliased `number_buffer`,
  which `clearRetainingCapacity()` on the next number overwrote and `deinit`
  freed. Duping `lexeme` into owned memory is **necessary and correct** for the
  reader path. The finding here is that the implementation now performs **three**
  allocations per number where one or two would suffice — it is not an argument
  to remove the dupe.
- **Evidence:**

  ```zig
  // tokenizer.zig:614  throwaway intermediate, built one append per digit
  var digits_buf: std.ArrayList(u8) = .empty;          // alloc #1 (freed at :646)
  digits_buf.appendSlice(allocator, lexeme[start..int_end]) ...;
  if (frac_len > 0) digits_buf.appendSlice(allocator, lexeme[frac_start..frac_end]) ...;
  ...
  // tokenizer.zig:642  SEC-0022 lexeme dupe (kept)
  const owned_lexeme = allocator.dupe(u8, lexeme) ...;  // alloc #2 (kept)
  // tokenizer.zig:645  normalized mantissa dupe (kept)
  const digits = allocator.dupe(u8, normalized) ...;    // alloc #3 (kept)
  ```

- **Cost:** Per number on the tokenizer `readValue` path **and** the reader
  `readValueFromReader` path: **3 allocations** (`digits_buf` ArrayList that is
  immediately freed, plus the two retained `owned_lexeme` and `digits` dupes),
  plus per-digit `appendSlice` growth on `digits_buf`. This is the same
  intermediate-ArrayList shape PERF-0004 flagged for `number.parseNumber` and
  left as a deferred residual; the SEC-0022 dupe added a *third* allocation on
  top. On number-dense documents parsed through the tokenizer/reader entry
  points (NDJSON streams, telemetry over a reader) this allocation churn
  dominates the numeric decode.
- **Root cause:** Two separate issues compounded. (1) `digits_buf` is a
  throwaway ArrayList used only to compute `normalized = digits_buf.items[lz..end]`
  — but for any number **without** an interior structure change (i.e. whenever
  the integer and fraction digits are already contiguous in `lexeme` with the
  decimal point in between, which after stripping is most reals, and for *all*
  pure integers the mantissa is a single contiguous run of `lexeme`), the
  normalized mantissa is a **sub-slice of `lexeme`** and needs no separate
  buffer. (2) `owned_lexeme` and `digits` are always two distinct allocations,
  even when `digits` is a sub-run of the lexeme bytes.
- **Optimization:** (1) Compute the normalized-mantissa bounds by index over
  `lexeme` directly (mirroring the PERF-0004 close in `number.parseNumber`),
  eliminating `digits_buf` for the contiguous case — fall back to a buffer only
  when integer and fraction must be concatenated across the removed `.`.
  (2) After duping `owned_lexeme`, point `digits` at the corresponding sub-slice
  of `owned_lexeme` (`owned_lexeme[mantissa_lo..mantissa_hi]`) instead of a
  second `dupe`, and let `freeValue` use the existing `n.lexeme.ptr != n.digits.ptr`
  aliasing guard (encode.zig already does this; tokenizer `freeValue` at
  tokenizer.zig:137 frees both unconditionally and would need the same alias
  check). That drops the common integer case from 3 allocations to 1.
- **How to verify:** Counting-allocator micro-bench of `readValue` /
  `readValueFromReader` over an array of 10k integers and 10k reals; expect
  allocations/number to drop from 3 → 1 (integers) / → 2 (reals needing
  concatenation). SEC-0022 ownership tests (tokenizer.zig:1834-1870) and the
  number normalization tests stay green; the `freeValue` alias guard must be
  added in lockstep to avoid a double-free.
- **Confidence:** `confidence::confirmed` for the 3-allocation count and that
  `digits_buf` is a throwaway (read at tokenizer.zig:614-646). `confidence::suspected`
  that the int case can always alias `lexeme` (needs to confirm the sign-strip
  and normalization never reorder bytes — for integers `start` only skips a
  leading `-` and leading zeros, both of which are sub-slice operations, so the
  alias is sound; the micro-bench sizes the win).

---

## PERF-0014: `isMultipleOf` adds an O(n) decimal-digit re-scan of both mantissas per call

- **Severity:** P4
- **File:** src/number.zig:219 (`isDecimalDigits(n.digits)` / `isDecimalDigits(div.digits)`),
  :13-18 (`isDecimalDigits`)
- **Category:** algorithmic
- **Status:** Deferred (cycle 3)
- **Resolution (cycle 3 — Deferred with rationale):** No code change. The O(n)
  `isDecimalDigits` re-scan is the deliberate, correctness-preserving cost of the
  SEC-0023 guard: it ensures a non-decimal mantissa (NaN/Infinity/`3.14`) short-
  circuits `isMultipleOf` to `false` instead of underflowing `(c - '0')`. Removing
  it safely requires the CBOR producers to never emit a non-decimal-only `.digits`
  in the first place — which is exactly the intermediate-buffer/normalization work
  tracked under the deferred PERF-0004/PERF-0012. The scan is a small, bounded extra
  pass over already-in-cache mantissa bytes, only on the `multipleOf` path — an
  acceptable trade for panic-safety and correctness. Not Closed (no code change);
  revisit alongside PERF-0004/PERF-0012.
- **Context — why it landed:** SEC-0023 added the guard so a non-decimal
  mantissa (NaN/Infinity/`3.14`) short-circuits to `false` instead of
  underflowing `(c - '0')`. Correct and necessary for the CBOR producers that
  bypass `parseNumber`. The cost is a small, bounded extra pass.
- **Evidence:**

  ```zig
  // number.zig:219 — runs on EVERY isMultipleOf call, before any modulus work
  if (!isDecimalDigits(n.digits) or !isDecimalDigits(div.digits)) return false;
  ```

  `isDecimalDigits` (number.zig:13) is a scalar `for` loop over every byte of the
  slice.
- **Cost:** For each schema `multipleOf` check, two linear scans of the dividend
  and divisor mantissas **in addition to** the existing digit loops that already
  walk the same bytes (the u64 fast path and big-int fallback both re-iterate
  `digits`). For short numbers (the common schema case) this is negligible; for
  pathologically long mantissas validated against `multipleOf` in a tight loop it
  doubles the per-call byte-touch count of the guard region. This is the lowest-
  priority finding — flagged for completeness, not because it is likely to matter.
- **Root cause:** The validity check is a separate pre-pass rather than being
  folded into the existing single walk of `digits` that the modulus computation
  already performs (which could detect a non-digit byte and bail in the same
  loop).
- **Optimization:** Fold the non-decimal-byte detection into the existing
  digit-accumulation loops (u64 fast path and big-int path) so a stray byte bails
  mid-walk, eliminating the dedicated pre-scan — or, since every `parseNumber`-
  produced `Number` is decimal-only by construction, set a `digits_decimal_only`
  bit on `Number` at construction time and check the bit instead of re-scanning
  (this touches the public `Number` layout, so measure first). Given P4 severity,
  doing nothing is also defensible.
- **How to verify:** Micro-bench `isMultipleOf` over 1M short Number pairs;
  expect a small cycles/call reduction when the pre-scan is folded in. SEC-0023
  panic-safety tests (number.zig:524-557) stay green.
- **Confidence:** `confidence::confirmed` that the guard is an extra O(n) pass
  (read at number.zig:219). `confidence::suspected` that it is ever a measurable
  cost — for typical short schema numbers it is in the noise.

---

### Notes / out of scope but observed

- `tokenizer.zig:538` `parseNumberToken` builds `digits` from the integer part only
  (the `else` branch at 589-592 admits "for now just use integer part") — a
  correctness gap in the streaming `readValue` number model, not a perf issue.
- `simd.zig:787` `BatchProcessor.findAllStrings` uses the legacy managed-ArrayList
  API (`.init(allocator)`, `.toOwnedSlice()`); it appears unused and is noted for
  cleanup, not performance.
