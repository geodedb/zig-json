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
- **Status:** Open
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

### Notes / out of scope but observed

- `tokenizer.zig:538` `parseNumberToken` builds `digits` from the integer part only
  (the `else` branch at 589-592 admits "for now just use integer part") — a
  correctness gap in the streaming `readValue` number model, not a perf issue.
- `simd.zig:787` `BatchProcessor.findAllStrings` uses the legacy managed-ArrayList
  API (`.init(allocator)`, `.toOwnedSlice()`); it appears unused and is noted for
  cleanup, not performance.
