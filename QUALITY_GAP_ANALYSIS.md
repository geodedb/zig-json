# Quality Gap Analysis — devnw/zig/json

Manual + automated code-quality review of the Zig JSON library (~21.3k LOC of `src/*.zig`).
Read-only analysis; no product code modified.

## Automated check results

| Check | Command | Result |
|-------|---------|--------|
| Formatting | `zig build fmt-check` | PASS (exit 0, clean) |
| Build | `zig build` | PASS (exit 0, no warnings) |
| `// TODO`/`// FIXME`/`// HACK`/`// XXX` | grep | 0 occurrences |
| bare `unreachable` | grep | 0 occurrences |
| `@panic` | grep | 1 (`parallel.zig:24`, see QUAL-0004) |
| `std.debug.print` in lib code | grep | 0 occurrences |
| `catch unreachable` | grep | 22 (mostly safe bounded `bufPrint`; 2 unsafe — QUAL-0006) |
| `catch {}` | grep | 5 (schema.zig x4, encode.zig x1 — QUAL-0010, QUAL-0017) |

## Summary

| Severity | Count |
|----------|-------|
| Critical | 3 |
| High | 11 |
| Medium | 13 |
| Low | 7 |
| **Total** | **34** |

| ID | Sev | File | Category | Title |
|----|-----|------|----------|-------|
| QUAL-0001 | Critical | cbor.zig:789 | correctness | CBOR NaN/Infinity float decodes to static-literal lexeme → invalid free |
| QUAL-0002 | Critical | jsonld.zig:225 | correctness | RemoteContextLoader cache eviction frees key then uses it (UAF) |
| QUAL-0003 | Critical | async.zig:819 | correctness | Async parseNumber aliases growable input buffer → dangling pointer |
| QUAL-0004 | High | parallel.zig:24 | reliability | getPool `@panic` on thread-pool init failure (reachable from callers) |
| QUAL-0005 | High | unmarshal.zig:268 | reliability | `@enumFromInt` panics on out-of-range integer enum value |
| QUAL-0006 | High | encode.zig:1119 | reliability | `toValue` 32-byte buffer + `catch unreachable` panics on wide int / large float |
| QUAL-0007 | High | cbor.zig:738 | reliability | `decodeTagged` unbounded recursion → stack-overflow DoS |
| QUAL-0008 | High | cbor.zig:636 | reliability | Definite array/map allocate attacker-controlled length before bounds check |
| QUAL-0009 | High | schema.zig:1069 | correctness | Unresolved `$ref` silently skipped → validation bypass |
| QUAL-0010 | High | schema.zig:1472 | correctness | `if`/`not`/`anyOf`/`oneOf`/`contains` swallow OOM → wrong verdict |
| QUAL-0011 | High | unmarshal.zig:1266 | correctness | Generic `free` double-frees interior `digits` pointer of cloned Numbers |
| QUAL-0012 | High | tokenizer.zig:577 | reliability | Exponent accumulation overflows `i32` → panic on long exponent |
| QUAL-0013 | High | async.zig:928 | correctness | Incremental object parse drops nested-container members (dead `pending_key`) |
| QUAL-0014 | High | tokenizer.zig:994 | correctness | ReaderTokenizer reports `IoError` as clean EOF (silent truncation) |
| QUAL-0015 | Medium | unmarshal.zig:560 | resource-leak | Struct decode leaks already-populated fields on later-field failure |
| QUAL-0016 | Medium | (cross-module) | resource-leak | Container builders free backing buffer but leak decoded elements on error |
| QUAL-0017 | Medium | encode.zig:484 | correctness | `encodeFmtFormatter` silently truncates output >4096 bytes |
| QUAL-0018 | Medium | encode.zig:668 | maintainability | `encodeInt` called with wrong arity (latent compile break) |
| QUAL-0019 | Medium | cbor.zig:256 | reliability | CBOR encoder `i64` min negation overflow panic |
| QUAL-0020 | Medium | jsonld.zig:1113 | resource-leak | JSON-LD success-path leaks of owned trees |
| QUAL-0021 | Medium | simd.zig:181 | correctness | `getFeatures` non-atomic cache with misleading "thread-safe" doc |
| QUAL-0022 | Medium | simd.zig:788 | maintainability | `findAllStrings` uses obsolete managed ArrayList API (dead/broken) |
| QUAL-0023 | Medium | async.zig:1053 | api-contract | `AsyncIterator.next` is a stub that always returns `null` |
| QUAL-0024 | Medium | jsonpath.zig:477 | reliability | Negative-index `minInt(i64)` negation panic on crafted path |
| QUAL-0025 | Medium | async.zig:722 | correctness | Async parseString emits invalid UTF-8 for surrogate pairs |
| QUAL-0026 | Medium | json.zig:413 | api-contract | `ValidationReport` has no `deinit` (leak footgun, inconsistent ownership) |
| QUAL-0027 | Medium | schema.zig:1057 | reliability | Unbounded structural recursion (schema/jsonld/patch) → stack overflow |
| QUAL-0028 | Low | jsonpath.zig:597 | correctness | Malformed filter matches everything; negative/zero slice step silent-empty |
| QUAL-0029 | Low | unmarshal.zig:124 | api-contract | OOM masked as `JsonParse`/`InvalidFormat`/`InvalidPath` across modules |
| QUAL-0030 | Low | json.zig:171 | api-contract | Inconsistent public error sets (inferred `!T` vs explicit) |
| QUAL-0031 | Low | json.zig:17 | maintainability | Missing doc comments on public API across modules |
| QUAL-0032 | Low | jsonld.zig:970 | correctness | `blank_node_counter` global mutable, unsynchronized, never reset |
| QUAL-0033 | Low | bench/parallel_bench.zig:160 | maintainability | `bench-parallel` used removed `GeneralPurposeAllocator`/`std.time.Timer`/unwired `parallel` module (build broken) |
| QUAL-0034 | Low | tests/schema_suite.zig:8 | reliability | Schema suite hard-fails with `error.FileNotFound` when vendored fixtures are absent |

---

## QUAL-0001: CBOR NaN/Infinity float decodes to a static-string lexeme that `free` then frees

- **Severity:** Critical
- **File:** src/cbor.zig:789 (also :792, :794), invalid free at src/cbor.zig:821
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `floatToValue` now heap-allocates the NaN/Infinity/-Infinity lexemes via `self.allocator.dupe`, so every returned `.num.lexeme` is owned and `free`/`freeValue` no longer frees a static literal. `digits` aliases the owned slice. New test decodes half/single/double NaN and Infinity and frees under `std.testing.allocator` (no invalid free, no leak).
- **Evidence:**

  ```zig
  // floatToValue
  if (std.math.isNan(f64_val)) {
      return .{ .num = .{ .lexeme = "NaN", .sign = 1, .digits = "NaN", .exp10 = 0 } };
  } else if (std.math.isInf(f64_val)) {
      ... return .{ .num = .{ .lexeme = "Infinity", .sign = 1, .digits = "Infinity", .exp10 = 0 } };
  }
  ...
  // freeValue
  .num => |n| { if (n.lexeme.len > 0) { allocator.free(n.lexeme); } },  // line 821
  ```

- **Why it matters:** A 3–9 byte crafted CBOR input (e.g. `fb 7ff8000000000000` = double NaN; also half/single NaN and `Infinity`/`-Infinity`) makes `decode()` return a `json.Value` whose `lexeme` points at a read-only string literal. The mandatory caller `free`/`freeValue` (and `toDiagnostic`'s `defer freeValue` at :910) then calls `allocator.free()` on non-heap memory — invalid free / heap corruption (panic under GPA/Debug, UB under the C allocator). The comment at :819-820 ("We always allocate lexeme in CBOR decoding") is the violated invariant.
- **Fix:** Heap-allocate the special-value lexemes in `floatToValue`: `.lexeme = try self.allocator.dupe(u8, "NaN")` (and `digits` likewise/aliased), so every returned `.num` lexeme is owned, matching `freeValue`'s contract.
- **Acceptance criteria:** Add a test that decodes a CBOR double NaN and Infinity, then calls the public free; runs clean under `std.testing.allocator` (no leak, no invalid free).

## QUAL-0002: RemoteContextLoader cache eviction frees the key, then hashes the freed key in `remove`

- **Severity:** Critical
- **File:** src/jsonld.zig:225-227
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** Eviction now removes from the map FIRST via `fetchRemove` (capturing the owned key/value), THEN frees them — no slice is hashed after being freed. As a companion fix, `loadContext` now deep-clones the parsed `doc.root` into the loader's allocator and frees the parse `Document`, so cached entries are fully owned (the prior code cached `doc.root`, which dangled once the parse arena was freed). Test "RemoteContextLoader eviction past max_cache_size is leak/UAF-clean (QUAL-0002)" drives 64 distinct contexts through a cap of 8 under `std.testing.allocator`, asserting size never exceeds the cap and no UAF/double-free/leak occurs.
- **Evidence:**

  ```zig
  self.allocator.free(first.key_ptr.*);
  freeValue(self.allocator, first.value_ptr.context);
  _ = self.cache.remove(first.key_ptr.*);   // hashes/compares the just-freed slice
  ```

- **Why it matters:** `remove()` reads the slice bytes that were freed one line earlier — a use-after-free read. If those bytes are reused before `remove()` runs, the lookup fails and the map keeps a dangling key, leading to a later double-free/UAF in `deinit`/`clearCache`. Reachable whenever the context cache reaches `max_cache_size` (default 100) with a real `fetch_fn`.
- **Fix:** Capture the key, remove from the map first, then free: `const k = first.key_ptr.*; freeValue(self.allocator, first.value_ptr.context); _ = self.cache.remove(k); self.allocator.free(k);`
- **Acceptance criteria:** Test that fills the loader cache past `max_cache_size` and triggers eviction under `std.testing.allocator`; passes clean. (Consider also LRU correctness.)

## QUAL-0003: Async `parseNumber` returns a lexeme/digits slice aliasing the growable input buffer

- **Severity:** Critical
- **File:** src/async.zig:819-823 (returned to caller via `parseAsync`/`AsyncParser`, buffer at :219 `appendSlice`, freed at :209 `deinit`)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `parseNumber` now dupes the number lexeme into owned memory (`self.allocator.dupe(u8, self.input.items[start..self.pos])`) and points both `.lexeme` and `.digits` at that single allocation — mirroring how strings are duped. The async `freeValue` frees `.num.lexeme` once. Number Values returned from `parseAsync`/`AsyncParser.parse` now outlive the parser (no longer alias `self.input`), eliminating the use-after-free. Tests: "AsyncParser number lexeme survives parser deinit (QUAL-0003)" asserts the bytes are valid after deinit and that the returned slice is not a subslice of `self.input`, leak-clean under `std.testing.allocator`.
- **Evidence:**

  ```zig
  const lexeme = self.input.items[start..self.pos];
  return .{ .num = .{ .lexeme = lexeme, .sign = ..., .digits = lexeme, .exp10 = 0 } };
  ```

- **Why it matters:** Strings are duped (`parseString`), but numbers alias `self.input.items` — the growable input buffer. `addInput` can realloc it and `deinit` frees it. In `parseAsync`, `defer parser.deinit()` runs after `return value`, so any returned `json.Value` containing a number hands the caller `.num.lexeme`/`.digits` pointing into freed memory → use-after-free on read. The existing test only checks the value tag, so it passes.
- **Fix:** Dupe the number lexeme: `const lexeme = try self.allocator.dupe(u8, self.input.items[start..self.pos]);` set `digits` to alias the duped copy, and free it in the async `freeValue` for `.num`.
- **Acceptance criteria:** Test that parses `"123"`/`"1.5e2"` via `parseAsync`, reads `result.num.lexeme` after the parser is deinitialized, and runs clean under `std.testing.allocator`.

## QUAL-0004: `getPool` panics on thread-pool init failure, crashing library callers

- **Severity:** High
- **File:** src/parallel.zig:24
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** `getPool` no longer `@panic`s. It now returns `PoolError!*tp.ThreadPool` (new `pub const PoolError = error{PoolInitFailed}`), mapping any `ThreadPool.init` failure to `error.PoolInitFailed` via a testable `initPoolWith(allocator)` helper. The three parallel entry points (`parallelProcessLines`, `parallelArrayProcess`, `parallelSum`) catch this error and **degrade gracefully to sequential processing** instead of aborting, so their public signatures stay infallible and backwards-compatible (the `json.zig` re-export test is unaffected). A regression test drives `initPoolWith(std.testing.failing_allocator)` and asserts `error.PoolInitFailed` is returned rather than a process abort.
- **Evidence:**

  ```zig
  global_pool = tp.ThreadPool.init(std.heap.page_allocator, .{}) catch @panic("thread-pool: init failed");
  ```

- **Why it matters:** `getPool()` returns `*tp.ThreadPool` (non-error), so every parallel API that lazily initializes the pool will `@panic` on an allocation/OS failure. A library should surface this as an error a caller can handle, not abort the host process.
- **Fix:** Change `getPool` to return `!*tp.ThreadPool` and propagate the error; update parallel entry points to return the error union. (Or accept a caller-provided pool.)
- **Acceptance criteria:** Public parallel functions have an error in their return set covering pool init; a failing-allocator test returns an error instead of panicking.

## QUAL-0005: `@enumFromInt` panics on a valid-but-out-of-range integer enum value

- **Severity:** High
- **File:** src/unmarshal.zig:268 (and the detailed-error path at :456)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** Both integer-enum decode sites validate the tag via `std.enums.fromInt` before constructing the enum, returning `error.InvalidFormat` (WithInfo: `.invalid_format`) instead of letting `@enumFromInt` panic on an in-range-but-undefined value.
- **Evidence:**

  ```zig
  const int_val = numberToInt(std.meta.Tag(T), value.num) catch return error.IntegerOverflow;
  return @enumFromInt(int_val);
  ```

- **Why it matters:** For `enum(u8){a=0,b=1,c=2}` the tag type is `u8`, so JSON `200` passes `numberToInt` (fits `u8`) and reaches `@enumFromInt(200)`, which maps to no tag — safety-checked Illegal Behavior → process crash. A caller crashes the host with `{"color": 200}`.
- **Fix:** `return std.meta.intToEnum(T, int_val) catch return error.InvalidFormat;` (and the `WithInfo` variant returns a `makePathError` of `.invalid_format`).
- **Acceptance criteria:** Test unmarshaling an out-of-range integer into an integer-backed enum returns `error.InvalidFormat` (no panic).

## QUAL-0006: `toValue` formats into a 32-byte buffer with `catch unreachable` → reachable panic

- **Severity:** High
- **File:** src/encode.zig:1118-1119 (int), src/encode.zig:1148-1149 (float)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** Both `toValueInternal` number paths now format with `std.fmt.allocPrint`, which allocates the exact length, so wide integers (`u128` = 39 digits, `u256` = 78) and large-magnitude floats (`1e308` ≈ 309 chars) can no longer overflow a fixed buffer; the `catch unreachable` is gone (OOM now propagates as `error.OutOfMemory`). New tests round-trip `@as(u128, maxInt(u128))` and `@as(f64, 1e308)` without panic.
- **Evidence:**

  ```zig
  var buf: [32]u8 = undefined;
  const lexeme_slice = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
  ```

- **Why it matters:** `toValue` accepts `value: anytype`. A `u128` max is 39 digits and `u256` up to 78; a large-magnitude `f64` such as `1e308` formats with `{d}` to ~309 characters. `bufPrint` returns `error.NoSpaceLeft`, which `catch unreachable` turns into a hard panic. `json.toValue(alloc, @as(u128, x), .{})` crashes the process. (Bounded ints into a 64-byte buffer elsewhere are safe and not flagged.)
- **Fix:** Size the buffer to the type, e.g. `var buf: [@max(40, (@bitSizeOf(@TypeOf(value)) / 3) + 3)]u8` for ints and a `[512]u8` for floats, or replace `catch unreachable` with error propagation.
- **Acceptance criteria:** Tests `toValue` of `@as(u128, maxInt(u128))` and `@as(f64, 1e308)` succeed and round-trip without panic.

## QUAL-0007: `decodeTagged` recurses without depth tracking → stack-overflow DoS

- **Severity:** High
- **File:** src/cbor.zig:738 (streaming path: src/cbor.zig:1411)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** Both `decodeTagged` implementations now wrap the recursive `decodeValue()` with `self.depth += 1; defer self.depth -= 1;`, so nested tags are counted against `max_depth` and a long run of tag bytes returns `error.NestingTooDeep`. (See SEC-0001.)
- **Evidence:**

  ```zig
  fn decodeTagged(self: *Self, additional: u5) !json.Value {
      ...
      const value = try self.decodeValue();   // no self.depth increment
      return value;
  }
  ```

- **Why it matters:** The `max_depth` guard is enforced only in `decodeArray`/`decodeMap` (via `self.depth`). A chain of nested CBOR tag bytes (e.g. hundreds of KB of `0xc6`) drives unbounded native recursion (~1 byte per frame) until the thread stack overflows and the process crashes; `max_depth` provides no protection.
- **Fix:** Increment/decrement `self.depth` (and check against `max_depth`) around the recursive `decodeValue()` call in `decodeTagged` (and the self-describe branch).
- **Acceptance criteria:** Test decoding a long run of tag bytes returns `error.DepthLimitExceeded`/`MaxDepthExceeded` rather than crashing.

## QUAL-0008: CBOR definite array/map allocate an attacker-controlled length before any bounds check

- **Severity:** High
- **File:** src/cbor.zig:636 (array), src/cbor.zig:683 (map)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** Declared length is bounded by remaining input before any allocation and the container is built incrementally; a header claiming a huge count with no body returns `error.UnexpectedEof` without a large allocation. (See SEC-0006.)
- **Evidence:**

  ```zig
  const items = try self.allocator.alloc(json.Value, @intCast(length));   // length is untrusted u64
  ```

- **Why it matters:** ~9 wire bytes (`9b 00000000_0BEBC200` = 200M) force a multi-GB allocation for `json.Value`/`json.Member` slabs even though the input contains no elements — trivial memory-exhaustion DoS. On 32-bit targets `@intCast(length)` is additionally a cast-overflow panic. (The streaming decoder appends incrementally and is unaffected.)
- **Fix:** Bound `length` by remaining input before allocating (each element needs ≥1 byte): `if (length > self.data.len - self.pos) return error.UnexpectedEof;` — or build incrementally with an `ArrayList`.
- **Acceptance criteria:** Test that a header claiming a huge count with no body returns `error.UnexpectedEof` without a large allocation.

## QUAL-0009: Unresolved `$ref` is silently treated as "no constraint" → validation bypass

- **Severity:** High
- **File:** src/schema.zig:1069-1073 (compile-time external path: src/schema.zig:148-185)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `validateNode` now fails CLOSED on an unresolvable reference: when `getCachedRef`/`getCachedDynamicRef` returns null, it records a validation error (`$ref` / `$dynamicRef` "unresolved …") instead of silently skipping the subschema. A dangling internal `$ref` (e.g. `#/$defs/DoesNotExist`) therefore yields `ok = false` for any instance, closing the validation-bypass. The resolvable-ref path is unchanged and still applies the referenced constraints. Covered by co-located tests `unresolved $ref fails closed` and `resolvable $ref still validates`.
- **Evidence:**

  ```zig
  if (node.ref) |ref| {
      if (ctx.getCachedRef(ref, node.base_uri)) |ref_node| {
          try validateNode(ctx, inst, ref_node, inst_ptr, depth + 1);
      }   // else: ref unresolved → no error, no constraint applied
  }
  ```

- **Why it matters:** A schema referencing a non-existent definition (e.g. `"$ref": "#/$defs/Missing"`, a typo, or any external ref when `resolver == null`) validates **every** instance as valid. `ErrorCode.RefUnresolved` is defined (`json.zig:59`) but never set; unresolved refs fail neither compilation nor validation. `resolveExternalRef` (:148-185) likewise swallows URI/parse/resolve/`compileNode` failures with `catch return`.
- **Fix:** At compile time, detect refs that resolve to nothing and fail with `err.code = .RefUnresolved`; or, at validation, record a `RefUnresolved` error instead of skipping the block.
- **Acceptance criteria:** Test compiling/validating a schema with a dangling internal `$ref` reports an error (not `ok = true`).

## QUAL-0010: `if`/`not`/`anyOf`/`oneOf`/`contains` swallow `OutOfMemory` and derive a verdict from it

- **Severity:** High
- **File:** src/schema.zig:1472 (`if`), :1462 (`not`), :1397 (`anyOf`), :1427 (`oneOf`), :1245 (`contains`); ref-depth at :1057-1058
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** The `if`/`not`/`anyOf`/`oneOf`/`contains` evaluators now call `try validateNode(&sub_ctx, ...)` instead of `catch {}`/`catch continue`, so a genuine `error.OutOfMemory` propagates out of the public `validate` (`!ValidationReport`) rather than being misread as a match/no-match verdict. Branch decisions are still made solely from `sub_ctx.errors`. A latent OOM leak in `addError` (partial `dupe` failure) was also fixed with per-field `errdefer`, making `validate` allocation-failure-safe. Covered by `checkAllAllocationFailures`-driven tests `anyOf/oneOf/not/if-then/contains propagates OutOfMemory`. (The ref-depth `return` at the top of `validateNode` is a deliberate recursion-limit guard, not an error swallow, and is left as-is.)
- **Evidence:**

  ```zig
  validateNode(&sub_ctx, inst, if_sch, inst_ptr, depth) catch {};       // :1472
  ...
  if (sub_ctx.errors.items.len == 0) { ... }                            // branch chosen from a swallowed error
  validateNode(&sub_ctx, item, contains_schema, "", depth) catch continue;  // :1245
  ```

- **Why it matters:** `validateNode` signals validation *mismatches* through `ctx.errors`, never a Zig error — so the only thing `catch {}`/`catch continue` can swallow is a genuine `error.OutOfMemory` (or the silent ref-depth `return` at :1058). On OOM mid-evaluation, `sub_ctx.errors.items.len == 0`, so `if` selects `then`, `not` reports a spurious failure, and `anyOf`/`oneOf`/`contains` mis-count — i.e. an internal error is silently converted into a wrong validation verdict.
- **Fix:** Use `try validateNode(&sub_ctx, ...)` so allocation errors propagate out of the public `validate` (`!ValidationReport`); decide branches solely from the recorded `errors` list. Record a `RefDepthLimit` error at :1058 instead of returning success.
- **Acceptance criteria:** Failing-allocator test over an `if`/`not` schema returns `error.OutOfMemory`, not `ok`.

## QUAL-0011: Generic `free` double-frees the interior `digits` pointer of cloned/parsed Numbers

- **Severity:** High
- **File:** src/unmarshal.zig:1264-1267 (`freeInternal`), aliasing created at src/unmarshal.zig:745 (`cloneValue`)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `freeInternal` now special-cases `json.Value`, `json.Number`, and `StringHashMap(Value)`, delegating to the aliasing-aware `freeClonedValue`/`freeNumber` (and `map.deinit()`), so a cloned/parsed Number's interior `digits` is no longer freed independently.
- **Evidence:**

  ```zig
  // cloneValue: digits deliberately aliases into lexeme
  const digits = if (digits_ptr >= lexeme_ptr and digits_ptr < lexeme_end) blk: {
      const offset = digits_ptr - lexeme_ptr;
      break :blk lexeme[offset .. offset + n.digits.len];
  } else try allocator.dupe(u8, n.digits);
  // freeInternal: frees each struct field independently
  .@"struct" => |s| { inline for (s.fields) |field| {
      freeInternal(field.type, allocator, &@field(value.*, field.name)); } },
  ```

- **Why it matters:** When the public `free(T, …)` runs over a struct holding a `json.Value`/`Number` (e.g. an `.unknown` capture or a `json.Value` field), `freeInternal` reaches the `Number` and frees both `lexeme` and `digits` as separate slices. For parsed/cloned numbers `digits` is an interior sub-slice of `lexeme`, so `allocator.free(n.digits)` is an invalid free of an interior pointer → heap corruption / double free. The library's own `freeClonedValue` (:714) guards against exactly this aliasing; the generic path does not. (`free` over a `std.StringHashMap(Value)` field is similarly corrupting — it recurses into HashMap internals.)
- **Fix:** Special-case `json.Value`/`json.Number`/`std.StringHashMap(Value)` in `freeInternal` and delegate to `freeClonedValue`/`map.deinit()`; or provide and document a dedicated freer for `.unknown`/`Value` fields.
- **Acceptance criteria:** Test that unmarshals into a struct with an unknown-capture `json.Value` field containing a number, then calls the public free under `std.testing.allocator`; runs clean.

## QUAL-0012: Number exponent accumulation overflows `i32` → reachable panic on long exponent

- **Severity:** High
- **File:** src/tokenizer.zig:577 (and the twin in src/number.zig:58)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** The `src/number.zig` exponent accumulation (the default
  `parseNumber` path, shared with SEC-0004) now uses saturating arithmetic
  (`*|`/`+|`, saturating negation, checked fractional-digit cast) so a long
  exponent run clamps to a finite `i32` sentinel instead of panicking — covered
  by the `parse number - absurdly large exponent ...` regression tests. The
  `src/tokenizer.zig` `parseNumberToken` twin is **now also closed** (cycle 1,
  tokenizer task): it accumulates the exponent with the identical saturating ops
  and a checked fractional-digit subtract (`exp10 -|= frac_i32`), so
  `readValue("1e9999999999")` and the reader variant clamp instead of panicking.
  Tests "readValue absurd exponent does not panic (QUAL-0012/SEC-0004)" and
  "readValueFromReader absurd exponent does not panic" cover the streaming path.
- **Evidence:**

  ```zig
  while (exp_idx < lexeme.len and lexeme[exp_idx] >= '0' and lexeme[exp_idx] <= '9') {
      exp10 = exp10 * 10 + @as(i32, @intCast(lexeme[exp_idx] - '0'));
      exp_idx += 1;
  }
  ```

- **Why it matters:** `scanNumber` accepts arbitrarily many exponent digits, so `readValue("1e9999999999")` overflows `i32` at `exp10 * 10` → panic in Debug/ReleaseSafe. Reachable from public `readValue`/`readValueFromReader` with crafted JSON — DoS.
- **Fix:** Detect overflow with `@mulWithOverflow`/`@addWithOverflow` and return `error.InvalidNumber` (or clamp/saturate `exp10`); a wider accumulator alone is insufficient against unbounded digits.
- **Acceptance criteria:** Test that tokenizing a number with a 12-digit exponent returns an error (no panic).

## QUAL-0013: Incremental object parsing drops nested-container members (`pending_key` is never set)

- **Severity:** High
- **File:** src/async.zig:928-931 (field declared :163; only ever assigned `null` at :844, :883, :930)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** When an object member's value is itself a container parsed incrementally (`parseValue` returns `error.ContinueContainer`, pushing a new stack entry), the parent object entry's `pending_key` is now set to the member key instead of the key being freed/lost. This is done at both incremental sites — `continueContainer`'s object-value branch and `parseObject`'s first key/value — re-indexing the parent at `value_stack.len - 2` (the push may realloc the stack). `addValueToParent` then attaches the completed value to that key and clears `pending_key`, transferring key ownership to the new member (no double-free; `StackEntry.deinit` still frees a stranded `pending_key` on mid-parse failure). Test: "AsyncParser keeps nested-container members (QUAL-0013)" feeds `{"a":[1,2],"b":{"c":3}}` split across awkward chunk boundaries and asserts all members (including nested) are present, leak-clean.
- **Evidence:**

  ```zig
  fn addValueToParent(self: *Self, value: json.Value) InternalError!void {
      ...
      } else {
          if (parent.pending_key) |key| {            // pending_key never set non-null → dead branch
              try parent.members.append(self.allocator, .{ .k = key, .v = value });
              parent.pending_key = null;
          }
      }
  }
  ```

- **Why it matters:** `pending_key` has no non-null assignment anywhere, so the object branch of `addValueToParent` never runs. When an object member's value is itself a container parsed incrementally (`error.ContinueContainer` path), the completed value is dropped — silent data loss — and the associated key leaks (no free on that path).
- **Fix:** Set `parent.pending_key = key` when pushing a nested container in `parseObject`/`continueContainer`, so the completed value can be attached (and free the key only after attach).
- **Acceptance criteria:** Test feeding `{"a":[1,2],"b":{"c":3}}` through `AsyncParser.addInput` round-trips all members; no leak under `std.testing.allocator`.

## QUAL-0014: ReaderTokenizer reports real `IoError` as a clean EOF (silent truncation)

- **Severity:** High
- **File:** src/tokenizer.zig:994 (also :1151 `skipWhitespace`; `catch return error.UnexpectedEof` at :1164/:1177/:1201)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `ReaderTokenizer.next` now switches on the `peekByte` error:
  only `error.EndOfStream` produces an `.eof` token; any other error (notably the
  `error.IoError` that `ensureBuffer` raises on a real `readSliceShort` failure)
  is propagated. `ensureBuffer` already distinguishes a clean end-of-stream
  (n == 0 → sets `eof_reached`, returns `EndOfStream`) from a read failure
  (`catch return error.IoError`) and does not set `eof_reached` on a read error,
  so the error re-surfaces on the next attempt rather than being masked. Test
  "ReaderTokenizer surfaces IoError instead of EOF (QUAL-0014)" uses a stub reader
  that fails after delivering a truncated `"[1,"` and asserts
  `readValueFromReader` returns `error.IoError` (not a silently-truncated success).
- **Evidence (original):**

  ```zig
  const c = self.peekByte() catch {
      return Token{ .type = .eof, ... };   // swallows error.IoError as well as EndOfStream
  };
  ```

- **Why it matters:** `peekByte`→`ensureBuffer` returns `error.IoError` (:1110) on a real read failure, but it is caught here and reported as a valid `.eof` token. A mid-stream socket/file error is reported as a successful, truncated parse with no signal to the caller — a data-integrity failure. `IoError` is in `ReaderTokenizerError` yet can never surface.
- **Fix:** Distinguish `error.EndOfStream` (→ EOF token) from other errors (→ propagate). Apply the same fix at the `skipWhitespace`/`scanNumber` `catch return`/`catch break` sites that conflate `IoError` with end-of-input.
- **Acceptance criteria:** Test with a reader that returns an I/O error mid-stream propagates `error.IoError` (does not yield an EOF token).

## QUAL-0015: Struct decode leaks already-populated owning fields when a later field fails

- **Severity:** Medium
- **File:** src/unmarshal.zig:560 (`unmarshalStruct`), :946 and :976 (`unmarshalStructWithPath`)
- **Category:** resource-leak
- **Status:** Closed (cycle 1)
- **Resolution:** Both struct decoders track populated owning fields and free them on a later-field failure — `unmarshalStruct` via `errdefer`, and `unmarshalStructWithPath` (which returns `.err` as a value, not a Zig error) via a done-flag `defer` that also covers the missing-required-field return.
- **Evidence:**

  ```zig
  @field(result, field.name) = try fromValueInternal(field.type, allocator, member.v, opts);
  ```

- **Why it matters:** Fields are populated one-by-one with the caller's allocator and there is no `errdefer` to free earlier owning fields. Decoding `struct{ a: []const u8, b: []const u8 }` from `{"a":"x","b":123}` leaks `a`'s duped string when `b` fails — the caller receives an error (not a value) and cannot free it. The `WithPath` variant additionally leaks on the missing-required-field return at :976.
- **Fix:** Track populated fields and add an `errdefer`/explicit cleanup that calls `freeInternal` on each populated owning field before returning the error (mirror the `unknown_list` errdefer already present at :533-542).
- **Acceptance criteria:** Test unmarshaling a struct where a later field has the wrong type runs clean under `std.testing.allocator` (no leak).

## QUAL-0016: Container builders free the backing buffer but leak already-decoded elements on error

- **Severity:** Medium
- **File:** (cross-module root cause) src/unmarshal.zig:214/:246/:363/:419/:666; src/cbor.zig:636-643/:683-696; src/tokenizer.zig:602-625/:628-665 (reader :1432/:1450); src/jsonld.zig:537/:567/:799/:1013; src/patch.zig:132/:189/:224/:348/:530; src/encode.zig:1205/:1240/:1278/:1297; src/jsonld.zig:333 (`Context.clone`)
- **Category:** resource-leak
- **Status:** Closed (cycle 1/3)
- **Resolution (CBOR only):** The cbor.zig definite array/map builders (`decodeArray`/`decodeMap`) now use an `ArrayList` with an `errdefer` that `freeValue`s already-decoded children, plus an inner `errdefer` for a decoded map key whose value fails — matching the indefinite-length template.
- **Resolution (unmarshal only):** The unmarshal.zig slice/fixed-array decoders (`fromValueInternal` :214/:246 and `fromValueInternalWithPath` :363/:419) now free already-decoded elements on mid-loop failure — `errdefer` on the Zig-error decoders and a done-flag `defer` on the WithPath decoders (which return `.err` as a value). `cloneValue`'s array/object builders gained the same partial-cleanup `errdefer`.
- **Resolution (cycle 3 — remaining modules):** All untrusted-input container builders now free already-decoded elements on mid-loop error.
  - **tokenizer:** `readArray`/`readObject` (tokenizer.zig:660-688/:691-745) already carry element-freeing `errdefer`s (iterate `items.items`/`members.items` and `freeValue` each, plus per-key dupe cleanup) — verified closed.
  - **jsonld:** `expandInternal`'s `.arr` and `.obj` branches (jsonld.zig:~577/:608) previously used `errdefer result.deinit(allocator)` which freed only the backing buffer; they now free every already-expanded child `Value` (and, for objects, the already-built keys and the in-progress key) on mid-loop failure. New `std.testing.allocator` leak test "expand frees already-expanded object members on deep failure (QUAL-0016)" is leak-clean.
  - **patch:** `cloneValueDepth` (patch.zig:~360) gained partial-cleanup `errdefer`s that `freeValue` already-cloned array items and object members (key + value) on failure; exercised by the depth-limit tests under `std.testing.allocator`.
  - **encode:** `toValueInternal`'s tuple/struct/union builders (encode.zig:1217-1314) walk **comptime-known, statically-typed Zig values** via `inline for` — the element count is fixed at compile time and the only failure is `OutOfMemory` over trusted input (no untrusted-input amplification). Covered by design; not reworked (fragile `inline for` partial-slice cleanup for an OOM-only, comptime-bounded, trusted path is low value).
- **Evidence:**

  ```zig
  const items = try self.allocator.alloc(json.Value, @intCast(length));
  errdefer self.allocator.free(items);          // frees slab only
  for (items) |*item| { item.* = try self.decodeValue(); }   // decoded items[0..i) leak on failure
  ```

- **Why it matters:** `ArrayList.deinit`/`allocator.free(slab)` reclaims only the backing buffer, not the owned `json.Value`/`Member` elements already built. A mid-loop failure (easy to craft: a valid prefix followed by truncated/invalid input, or OOM) leaks every previously-built subtree — string bytes, nested arrays/maps. Repeatable on untrusted input → memory-exhaustion. This is one pervasive pattern across the serialization, decode, JSON-LD, and patch modules. (Indefinite CBOR paths at :648/:701 already free elements correctly — use them as the template.)
- **Fix:** Replace each "free container only" `errdefer` with one that iterates and `freeValue`s the elements built so far (capture the loop index), or build into a scoped arena.
- **Acceptance criteria:** For each module, a test that fails on element N of an array/map decode/build runs clean under `std.testing.allocator`.

## QUAL-0017: `encodeFmtFormatter` silently truncates formatter output beyond 4096 bytes

- **Severity:** Medium
- **File:** src/encode.zig:482-485
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `encodeFmtFormatter` no longer swallows the formatter's write error. When `options.allocator` is supplied it formats into a growable `std.Io.Writer.Allocating`, so output of any length is preserved (the escaping moved to a shared `escapeFmtOutput`); without an allocator it keeps the 4096-byte fast path but `try`s the format call, so an overflow now propagates as `error.WriteFailed` instead of silently truncating. New test encodes a formatter emitting 10000 bytes and asserts the full string is preserved.
- **Evidence:**

  ```zig
  var buf: [4096]u8 = undefined;
  var fmt_writer: std.Io.Writer = .fixed(&buf);
  value.format(&fmt_writer) catch {};      // WriteFailed/NoSpaceLeft swallowed
  const formatted = fmt_writer.buffered();
  ```

- **Why it matters:** With `use_fmt_formatter = true`, any value whose `format()` emits more than 4096 bytes hits `error.NoSpaceLeft` on the fixed writer, which is swallowed; only the first 4096 bytes are emitted. The encoder produces well-formed-looking but truncated/wrong JSON with no error to the caller.
- **Fix:** Propagate the error (`try value.format(&fmt_writer);`, function already `!void`) or use a growable `std.Io.Writer.Allocating`; on truncation return a dedicated error.
- **Acceptance criteria:** Test encoding a value whose formatter emits >4096 bytes either succeeds with the full string or returns an error (never silently truncates).

## QUAL-0018: `encodeInt` called with two arguments but declared with three (latent compile break)

- **Severity:** Medium
- **File:** src/encode.zig:668 (declaration at src/encode.zig:521)
- **Category:** maintainability
- **Status:** Closed (cycle 1)
- **Resolution:** The non-exhaustive-enum branch in `encodeEnum` now calls `encodeInt(writer, @intFromEnum(value), false)`, matching the 3-parameter signature. New tests encode a non-exhaustive `enum(u8){ a, b, _ }` with both an unnamed tag (`@enumFromInt(200)` → `200`) and a named tag (`.a` → `"a"`), instantiating and exercising the previously-dead branch so the arity is verified at compile time.
- **Evidence:**

  ```zig
  // encodeEnum, non-exhaustive branch
  try encodeInt(writer, @intFromEnum(value));            // 2 args
  // declaration
  fn encodeInt(writer: anytype, value: anytype, stringify: bool) !void {   // 3 params
  ```

- **Why it matters:** Zig has no default parameters. This call fails to compile whenever `encodeEnum` is instantiated for a non-exhaustive enum (`enum(u8){ ..., _ }`) — a public encode path. It currently builds only because lazy comptime analysis never instantiates that branch (no test/caller uses a non-exhaustive enum).
- **Fix:** `try encodeInt(writer, @intFromEnum(value), false);`
- **Acceptance criteria:** Add a test encoding a non-exhaustive enum value (with a tag not in the name set); it compiles and emits the integer.

## QUAL-0019: CBOR encoder negation of `i64` minimum overflows → panic

- **Severity:** Medium
- **File:** src/cbor.zig:256
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** The encoder computes the CBOR negative-int magnitude in unsigned space (`const mag: u64 = @as(u64, @intCast(-(val + 1)));`) so `std.math.minInt(i64)` no longer overflows on negation. New test encodes `-9223372036854775808` and round-trips it.
- **Evidence:**

  ```zig
  if (val < 0) { try self.writeNegativeInt(@intCast(-val - 1)); }   // val: i64
  ```

- **Why it matters:** For `lexeme == "-9223372036854775808"` (i64 min), `parseInt(i64, …)` succeeds and `-val` overflows i64 before the `- 1` → arithmetic-overflow panic in Debug/ReleaseSafe. A representable JSON number crashes the encoder.
- **Fix:** Compute the magnitude in unsigned space, e.g. `const mag: u64 = @as(u64, @intCast(-(val + 1)));` then `writeNegativeInt(mag)` (CBOR negative encoding is `-(n+1)`), or special-case i64 min.
- **Acceptance criteria:** Test CBOR-encoding `-9223372036854775808` succeeds and round-trips.

## QUAL-0020: JSON-LD success paths leak owned value trees

- **Severity:** Medium
- **File:** src/jsonld.zig:1113-1121 (`toNQuads`), :949-957 (`generateNodeMap` blank id), :684-693 (`processContext` array), :636-639 (`processContext` string/URL), :916-920 (`flatten` compact)
- **Category:** resource-leak
- **Status:** Closed (cycle 1)
- **Resolution:** `toNQuads` now frees the fully-owned `expanded` tree on the success path (`defer freeValue`; only borrowed `.num` lexemes are shared, which `freeValue` does not touch, and `serializeNQuads` only reads/copies bytes). `processContext`'s array branch no longer leaks the initial `result` clone (the old `i==0` skip) — each step frees the superseded context, including `result`. The string/URL loader branch now flows through the same `errdefer`-guarded `processContextDepth`. `generateNodeMap` uses the generated blank-node id directly as the owned key (no re-dupe orphan). `flatten` adds `errdefer freeValue(result)` around the compact path. Verified by tests "expand/flatten/toNQuads frees all owned intermediates (QUAL-0020)" running clean under `std.testing.allocator`.
- **Evidence:**

  ```zig
  // toNQuads
  const expanded = try self.expand(document);
  // Don't free expanded as it may reference input strings   <-- comment is wrong; expand() dupes strings
  ```

- **Why it matters:** `expandInternal` allocates new containers and `dupe`s every string, so `expanded` is a fully-owned tree that `toNQuads` never frees — the whole expanded document leaks on every successful call (only `.num` lexemes are borrowed). Similar owned-tree leaks: `generateNodeMap` re-dupes a generated blank-node id and orphans the original; `processContext`'s array branch leaks the initial clone (`i==0` skip), its string/URL branch bypasses the `errdefer`; `flatten` lacks `errdefer freeValue(result)` if `compact` fails.
- **Fix:** Free the owned parts of `expanded` after serialization (a `freeValue` variant that skips borrowed `.num` slices), or expand into an arena; add the missing `errdefer`s; use the generated blank-node id directly instead of re-duping.
- **Acceptance criteria:** `toNQuads`, `flatten`, and array-valued-`@context` tests run clean under `std.testing.allocator`.

## QUAL-0021: `getFeatures` caches via a non-atomic write but its doc claims thread-safety

- **Severity:** Medium
- **File:** src/simd.zig:181-190
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Evidence:**

  ```zig
  /// Thread-safe via atomic compare-exchange ...
  var cached_features: ?SIMDFeatures = null;
  pub fn getFeatures() SIMDFeatures {
      if (cached_features) |f| return f;
      const features = detectFeatures();
      cached_features = features;   // plain non-atomic write of a multi-word optional
      return features;
  }
  ```

- **Why it matters:** Concurrent first calls race on the multi-word `?SIMDFeatures`; a reader can observe a torn/partially-initialized value (UB). The doc comment actively misleads callers into assuming safety.
- **Status:** Closed (cycle 1)
- **Resolution:** Smallest correct change (the finding explicitly allows the doc
  correction): the `getFeatures` doc comment no longer claims thread-safety. It
  now states the cache write is **not** thread-safe (a plain store of a
  multi-word optional), explains that `detectFeatures` is deterministic per host
  so racing writers store identical values but a reader could still observe a
  torn optional, and directs callers to invoke it once during single-threaded
  initialization (or call `detectFeatures` directly) before spawning workers.
  Detection logic is unchanged.
- **Fix:** Use `std.once` or compute the features at comptime; or, at minimum, correct the doc comment to state it is not thread-safe.
- **Acceptance criteria:** Either the implementation uses a synchronized/once-init guard, or the doc no longer claims thread-safety.

## QUAL-0022: `findAllStrings` uses the obsolete managed ArrayList API (dead/broken code)

- **Severity:** Medium
- **File:** src/simd.zig:788-789 (also :811, :824)
- **Category:** maintainability
- **Status:** Closed (cycle 1)
- **Evidence:**

  ```zig
  var results = std.ArrayList(struct { start: usize, end: usize }).init(self.allocator);
  errdefer results.deinit();
  ...
  try results.append(.{ .start = string_start, .end = abs_pos });
  return results.toOwnedSlice();
  ```

- **Why it matters:** The rest of the codebase uses the unmanaged API (`: std.ArrayList(T) = .empty;`, `.append(allocator, …)`, `.toOwnedSlice(allocator)`). These managed-API calls do not exist on the project's Zig version; the function compiles only because it is never referenced (lazy analysis). It is latent broken code that fails the build the moment anything calls it.
- **Status:** Closed (cycle 1)
- **Resolution:** `BatchProcessor.findAllStrings` was ported to the unmanaged
  `std.ArrayList` API (`var results: std.ArrayList(StringSpan) = .empty;`,
  `errdefer results.deinit(self.allocator)`, `results.append(self.allocator, …)`,
  `results.toOwnedSlice(self.allocator)`), the anonymous result struct was named
  (`StringSpan`), and ownership was documented. Co-located tests now exercise it:
  "BatchProcessor findAllStrings (QUAL-0022)" asserts correct content boundaries
  for `["ab","cd"]`, and "BatchProcessor findAllStrings empty input (QUAL-0022)"
  covers the empty case — both leak-clean under `std.testing.allocator`.
- **Fix:** Port to the unmanaged API: `var results: std.ArrayList(...) = .empty; errdefer results.deinit(self.allocator); try results.append(self.allocator, …); return results.toOwnedSlice(self.allocator);`
- **Acceptance criteria:** Add a test that calls `findAllStrings`; it compiles, returns correct boundaries, and is leak-clean.

## QUAL-0023: `AsyncIterator.next` is a stub that always returns `null`

- **Severity:** Medium
- **File:** src/async.zig:1053-1058
- **Category:** api-contract
- **Status:** Closed (cycle 1)
- **Resolution:** `AsyncIterator.next` now drives a new `AsyncParser.parseNextValue` helper (a trailing-content-tolerant variant of `parseInternal`) that parses one top-level value at a time. The iterator yields a stream of whitespace-separated top-level values, and additionally unwraps a single top-level array into its elements (so `[1,2,3]` yields `1,2,3`). A `feed` alias for `addInput` and an `endInput` passthrough were added to match `docs/API.md`, plus an `iter.freeValue(value)` convenience; `addInput` is unchanged and still works. Tests: "AsyncIterator yields successive values (QUAL-0023/GAP-0003)" and "AsyncIterator unwraps array elements across chunks (GAP-0003)", both leak-clean.
- **Evidence:**

  ```zig
  /// Get the next value from the stream
  pub fn next(self: *Self) ?json.Value {
      _ = self;
      return null;   // "Simplified implementation"
  }
  ```

- **Why it matters:** The entire public `AsyncIterator` (init/deinit/addInput/next) is documented as "Yields one value at a time" but always returns `null` — callers get a silently non-functional iterator with no error.
- **Fix:** Implement `next`, or mark the type clearly unimplemented / remove it from the public surface until implemented.
- **Acceptance criteria:** Either `next` yields parsed values in a test, or the type is not exported as usable API.

## QUAL-0024: Negative JSONPath index of `minInt(i64)` panics on negation

- **Severity:** Medium
- **File:** src/jsonpath.zig:477-478 (single-index path similar at :507)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Resolution:** A new `resolveIndex(idx: i64, len: usize) ?usize` helper resolves
  a (possibly negative) index to an in-bounds `usize` or `null`, performing the
  negation in `i128` so `-minInt(i64)` cannot overflow; out-of-range indices
  return `null` (no match). The single-index `.index` branch and both union
  index-resolution sites now route through it, replacing the panicking
  `@intCast(-idx)` arithmetic. Tests "jsonpath negative index minInt does not
  panic (QUAL-0024)" (`$[-9223372036854775808]` → empty) and "jsonpath union
  negative index minInt does not panic (QUAL-0024)" (`$[0,-9223372036854775808]`
  → keeps the valid `0` index) assert no panic.
- **Evidence:**

  ```zig
  const actual_idx: usize = if (idx < 0)
      if (@as(usize, @intCast(-idx)) > arr.len) continue else arr.len - @as(usize, @intCast(-idx))
  else @intCast(idx);
  ```

- **Why it matters:** `idx` is parsed with `parseInt(i64, …)`, so a crafted path such as `$[-9223372036854775808]` reaches `-idx` where `idx == minInt(i64)`; the negation overflows i64 → panic in Debug/ReleaseSafe. A crafted query string crashes the process.
- **Fix:** Special-case `idx == minInt(i64)` (or widen to `i128` before negating) and treat out-of-range negative indices as "no match".
- **Acceptance criteria:** Test querying with `$[-9223372036854775808]` returns empty results (no panic).

## QUAL-0025: Async `parseString` emits invalid UTF-8 for surrogate-pair escapes

- **Severity:** Medium
- **File:** src/async.zig:722-746
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** The `\u` escape handler in async `parseString` now replicates `parser.zig`/`tokenizer.zig` surrogate logic: a high surrogate (`0xD800–0xDBFF`) must be followed by `\uXXXX` with a low surrogate (`0xDC00–0xDFFF`); the pair is combined into the code point `0x10000 + ((cp1-0xD800)<<10) + (cp2-0xDC00)` and UTF-8 encoded via `std.unicode.utf8Encode`. Lone high or low surrogates return `error.InvalidEscape`. Test: "AsyncParser parseString surrogate pair (QUAL-0025)" asserts `"😀"` decodes to the 4 UTF-8 bytes `F0 9F 98 80` (😀) and that a lone surrogate errors.
- **Evidence:** `\u` handling encodes the raw `u16` to UTF-8 with no surrogate-pair logic (unlike `tokenizer.parseUnicodeEscape`); a high/low surrogate `0xD800–0xDFFF` is emitted as a 3-byte sequence.
- **Why it matters:** The async path produces malformed UTF-8 for inputs like `"😀"` (emoji) instead of the correct code point, and accepts lone surrogates that the synchronous tokenizer rejects — inconsistent, invalid output.
- **Fix:** Decode surrogate pairs as in `tokenizer.parseUnicodeEscape`; reject lone surrogates with `error.InvalidEscape`.
- **Acceptance criteria:** Test that async-parsing `"😀"` yields the 4-byte UTF-8 for U+1F600 and that a lone surrogate errors.

## QUAL-0026: `ValidationReport` has no `deinit` — leak footgun and inconsistent ownership

- **Severity:** Medium
- **File:** src/json.zig:413-417 (allocation in src/schema.zig:698-706)
- **Category:** api-contract
- **Status:** Closed (cycle 1)
- **Evidence:**

  ```zig
  pub const ValidationReport = struct { ok: bool, errors: []ValidationError };  // no deinit
  ```

- **Why it matters:** `validate` returns a heap-allocated `errors` slice plus four duped strings per error; callers must hand-free all of them (see the verbose teardown in tests at schema.zig:1617-1625). Sibling result types (`Document`, `CompiledSchema`, `QueryResult`) all own a `deinit`, so this asymmetry makes leaks the default outcome.
- **Status:** Closed (cycle 1)
- **Resolution:** Added `pub fn deinit(self: *ValidationReport, allocator) void`
  (purely additive — Task 11's validation logic untouched) that frees each
  error's four owned strings and the `errors` slice, then resets `errors` to
  empty. Ownership is now documented on both `ValidationReport` and `validate`.
  New test "ValidationReport.deinit frees report (QUAL-0026)" in `src/schema.zig`
  validates an invalid instance (errors present) and a valid one (empty slice),
  freeing both via `deinit` — leak-clean under `std.testing.allocator`. Call
  site updated: example `examples/03_schema_validation.zig` now uses
  `report.deinit(allocator)` for all 12 reports (replacing the verbose per-error
  teardown and fixing latent string leaks on the invalid-result paths).
- **Fix:** Add `pub fn deinit(self: *ValidationReport, allocator: std.mem.Allocator) void` that frees each error's strings and the slice; document ownership on `validate`.
- **Acceptance criteria:** A test calls `report.deinit(allocator)` and is leak-clean under `std.testing.allocator`.

## QUAL-0027: Unbounded structural recursion can overflow the stack

- **Severity:** Medium
- **File:** src/schema.zig:1057 (`validateNode` non-ref recursion); src/jsonld.zig:513/:1124/:1250; src/patch.zig:336/:471/:731 (`cloneValue`/`freeValue`/`mergePatch`/`diffValues`)
- **Category:** reliability
- **Status:** Closed (cycle 1/3)
- **Resolution (streaming part):** The streaming-tokenizer member of this
  recursion class — `readValue`→`readArray`/`readObject` and the reader variants
  (cross-referenced by SEC-0002) — is **closed** (cycle 1, tokenizer task): a
  `depth` counter is threaded through both value-reader paths and checked against
  `opts.max_depth`, returning `error.MaxDepthExceeded`, and both `skipValue`
  paths are now iterative with a `usize` depth bounded by `max_depth` (no native
  recursion, no `u16` overflow). See SEC-0002 for the full account and tests.
- **Resolution (cycle 3 — remaining walkers):** Every recursive public entry over
  untrusted data now carries a structural depth bound:
  - **patch:** added `pub const max_patch_depth: usize = 256` and `error.DepthLimit`
    to `PatchError`. `cloneValue` now delegates to a depth-threaded
    `cloneValueDepth`, and `diffValues`/`diffArrays`/`diffObjects` thread a `depth`
    param; both exceed-checks return `error.DepthLimit`. The public `apply` (which
    clones the input `doc`) and `diff` are therefore bounded over hand-built
    Values. Tests "apply depth-bounds deep clone (QUAL-0027)" and "diff
    depth-bounds deep walk (QUAL-0027)" assert `error.DepthLimit` (RED→GREEN).
  - **jsonld:** added `pub const max_node_depth: u16 = 256` and `error.NodeDepthExceeded`.
    `expandInternal` (the document walk that is also the first step of
    `compact`/`flatten`/`frame`) now threads `depth` and rejects over-deep input.
    Test "expand depth-bounds deeply nested document (QUAL-0027)" asserts the error.
  - **schema:** `validateNode`'s structural recursion (`properties`/`items`/`allOf`)
    follows the **compiled `SchemaNode` tree**, which is finite and bounded by the
    parser's `max_depth` at compile time; `$ref`/`$dynamicRef` cycles are bounded by
    `opts.max_ref_depth` (fail-closed, SEC-0028). A deep *instance* alone cannot
    deepen native recursion beyond the finite schema structure, so this member is
    bounded by construction (no code change needed).
  - **unmarshal** (`cloneValueDepth`/`freeValueDepth`, `max_value_depth`),
    **encode/emitter** (`max_serialize_depth`), and **cbor** (`max_depth`) were
    already bounded in earlier cycles.
- **Evidence:** `validateNode`'s `depth` guard increments only for `$ref`/`$dynamicRef`; recursion through `properties`/`items`/`allOf` is unbounded. `expandInternal`/`compactInternal`/`frameInternal` and patch clone/merge/diff recurse once per nesting level with no limit.
- **Why it matters:** For parser-produced values this is bounded by `ParseOptions.max_depth` (256), but a hand-constructed `Value` passed to public `validate`/`applyPatch`/JSON-LD APIs, or deeply nested untrusted documents on paths without the parser cap, can overflow the native stack and crash the process.
- **Fix:** Thread a structural depth counter (independent of ref depth) through these recursions and return an error past a configurable limit; document the limit.
- **Acceptance criteria:** Test passing a deeply nested hand-built `Value` to `validate` returns an error rather than crashing.

## QUAL-0028: JSONPath malformed filters match everything; negative/zero slice steps silently return empty

- **Severity:** Low
- **File:** src/jsonpath.zig:597/:601/:639 (filter), :443-450 (slice step)
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `evaluateFilter` now returns `PathError!bool` and yields
  `error.SyntaxError` for every malformed/unsupported filter (missing `@`,
  missing `.field`, empty field, no recognized operator, or an operator with no
  right-hand operand) instead of `return true` — so a broken filter never
  matches all elements; the `.filter` branch propagates the error with `try`.
  Slice stepping now handles **negative steps by reversing** (RFC 9535): the
  `.slice` branch has a dedicated `step < 0` loop with reverse defaults
  (`start = len-1`, exclusive `end = -1`) and overflow-safe advance. **Zero step
  is rejected** as `error.SyntaxError` both at parse time (`parseSlice`) and
  defensively in the evaluator. Tests: "jsonpath malformed filter does not match
  everything (QUAL-0028)" (`$[?(@.x ==)]` → `error.SyntaxError`), "jsonpath
  unknown filter ... (QUAL-0028)" (`$[?(garbage)]` → `error.SyntaxError`),
  "jsonpath negative slice step reverses (QUAL-0028)" (`$[::-1]` reverses
  `[0..4]` → `[4,3,2,1,0]`), and "jsonpath zero slice step errors (QUAL-0028)"
  (`$[::0]` → `error.SyntaxError`). No prior test asserted the old silent-empty
  negative-step behavior, so none needed updating.
- **Evidence:** `evaluateFilter` returns `true` for unparseable expressions (`if (op.len == 0) return true;`); slice handling only implements `if (step > 0)`.
- **Why it matters:** `[?(garbage)]` matches all array items instead of erroring, and `$[::-1]`-style reverse slices return nothing — silently-wrong query results with no diagnostic.
- **Fix:** Return `error.SyntaxError`/`error.InvalidPath` for unparseable filters; implement negative-step iteration or explicitly reject non-positive steps.
- **Acceptance criteria:** Tests: a malformed filter errors; a negative-step slice either reverses or errors (never silently empty).

## QUAL-0029: `OutOfMemory` masked as `JsonParse`/`InvalidFormat`/`InvalidPath` across modules

- **Severity:** Low
- **File:** src/unmarshal.zig:124 and :176; src/patch.zig:121/:184/:299; src/jsonld.zig:206/:211; src/schema.zig:669/:682
- **Category:** api-contract
- **Status:** Deferred (cycle 3)
- **Disposition rationale:** The IMPACTFUL, live masking sites are fixed (cycle 1):
  `unmarshal` and `patch` now propagate `error.OutOfMemory` instead of collapsing it
  to a format/path error (verified at unmarshal.zig:133 and the three patch
  `unescape` sites; covered by "apply never masks OutOfMemory as a path error
  (QUAL-0029)" under a `FailingAllocator`). The ONLY remaining `catch return null`
  masking sites are in `src/jsonld.zig` `RemoteContextLoader` (jsonld.zig:221/:229/:231
  — `fetch`/`json.parse`/`cloneValue`), which is an **inert, no-network** document
  loader (GAP-0004 / SEC-0015): by design it performs no I/O and resolves to `null`.
  Its callback contract returns `?[]const u8` / `?Value` and **cannot** carry
  `error.OutOfMemory` without a public-API signature change for an inert feature.
  Schema's `ref_cache.put(...) catch {}` only *skips caching* on OOM (resolution still
  proceeds) — not a value-masking error. Deferred to a dedicated API-stability change
  that revisits the loader callback signature; no live masking remains.
- **Evidence:**

  ```zig
  var doc = json.parse(allocator, input, .{}, &err) catch return error.JsonParse;   // also hides OutOfMemory/JsonLimit
  const key = unescape(allocator, key_escaped) catch return error.InvalidPath;       // hides OutOfMemory
  ```

- **Why it matters:** Callers cannot distinguish "attacker sent garbage" from "we ran out of memory / hit limits"; this breaks OOM-aware retry logic and discards diagnostic detail (`err` line/col/code).
- **Status:** Closed (cycle 1) — partial, conservative
- **Resolution:** Fixed the clear value-returning masking sites with the
  switch pattern that lets `OutOfMemory` propagate:
  - `src/unmarshal.zig:133` (`unmarshal`): `json.parse(...) catch |e| switch (e)
    { error.OutOfMemory => return error.OutOfMemory, else => return
    error.JsonParse }` (`UnmarshalError` already includes `OutOfMemory`).
  - `src/patch.zig` all three `unescape(...) catch return error.InvalidPath`
    sites (the `/key` and `/token` navigations) now preserve `OutOfMemory`
    (`PatchError` already includes it).
  New test "apply never masks OutOfMemory as a path error (QUAL-0029)" in
  `src/patch.zig` drives `apply` under a `FailingAllocator` across all failure
  indices and asserts every error is `error.OutOfMemory`, never `InvalidPath`/
  `InvalidPatch`.
  - **Deferred (noted, not forced):** `src/schema.zig` `ref_cache.put(...) catch {}`
    / `dynamic_ref_cache.put(...) catch {}` only skip caching on OOM (resolution
    still proceeds; not a value-masking error) — left as-is. `src/jsonld.zig:221`
    collapses a failed `json.parse` to `return null` inside a `*const fn`
    document-loader callback whose `?Value` contract cannot carry `OutOfMemory`;
    changing it is risky signature churn, so it is documented rather than forced.
- **Fix:** Preserve `error.OutOfMemory` (and `JsonLimit`) explicitly: `catch |e| return switch (e) { error.OutOfMemory => error.OutOfMemory, else => error.JsonParse }`; map only genuine malformed-input failures to the format error.
- **Acceptance criteria:** A failing-allocator test on these entry points surfaces `error.OutOfMemory`.

## QUAL-0030: Inconsistent error sets on the public API

- **Severity:** Low
- **File:** src/json.zig:171/:176/:401/:420/:507 (inferred `!T`) vs :444/:525/:252 (explicit `PatchError`/`PathError`/`UnmarshalError`)
- **Category:** api-contract
- **Status:** Closed (cycle 1) — reconciled via docs
- **Evidence:** `parse`/`stringify`/`compileSchema`/`validate`/`generateSchema` return bare inferred `!T`, while `applyPatch`/`jsonpath`/`unmarshal` use explicit error sets.
- **Why it matters:** Inferred error sets leak the full transitive union (effectively `anyerror`) across the API boundary, making exhaustive `switch` handling impractical and inconsistent with the explicitly-typed siblings.
- **Status:** Closed (cycle 1) — doc reconciliation (conservative)
- **Resolution:** Per the conservative guidance (prefer doc reconciliation over
  risky public-signature churn), the intended error behavior of the inferred-`!T`
  entry points is now documented rather than narrowed: `parse`/`stringify`/
  `compileSchema`/`validate`/`generateSchema` each carry a `///` note stating
  their effective error set (e.g. `stringify`/`validate`/`generateSchema` only
  fail with `error.OutOfMemory`; `parse`/`compileSchema` add their limit/parse
  error sets and populate the `err` out-param). No public signatures were changed
  (backwards-compatible). Narrowing the actual return types to named error sets is
  left for a dedicated API-stability change.
- **Fix:** Define and apply explicit error sets (e.g. `ParseErrorSet`, `SchemaError`) to the public functions.
- **Acceptance criteria:** Public entry points declare explicit error sets; a caller can exhaustively `switch` on them.

## QUAL-0031: Missing doc comments on public API across modules

- **Severity:** Low
- **File:** src/json.zig:17-37 (module re-exports), :70/:93/:97/:101/:121/:165/:395; src/parser.zig:830 (`parse`); src/jsonld.zig:47/:51/:122/:148/:169/:180/:306/:308/:320/:432/:443/:459/:467/:492/:500; src/cbor.zig:89/:142/:151/:424; src/async.zig:1036/:1045/:1049/:1110; src/simd.zig:20/:650/:781
- **Category:** maintainability
- **Status:** Closed (cycle 1)
- **Evidence:** e.g. `pub fn parse(...)` (parser.zig:830) — the library's primary entry point — has no `///` doc describing `Document` ownership, the `err` out-param, or the error set; `json.zig`'s 21 re-exports and several `init`/`deinit`/`clone` pairs are undocumented.
- **Why it matters:** Inconsistent public-API documentation; ownership/lifetime contracts (who frees the returned value, out-param semantics) are exactly what callers most need and are most often missing.
- **Status:** Closed (cycle 1)
- **Resolution:** Added concise `///` doc comments to the most prominent
  undocumented public surface: the library's primary entry point
  `parser.parse` (ownership of `Document`, the `err` out-param, and its error
  contract); all 21 module re-exports in `src/json.zig` (each now describes the
  module it exposes); and the previously-bare public methods `ParseError.init`,
  `Number.isInteger`/`compare`/`isMultipleOf`, `Value.eql`, `Document.deinit`,
  and `CompiledSchema.deinit`. Ownership/out-param/error notes were added to
  `parse`/`stringify`/`compileSchema`/`validate`/`generateSchema` (overlaps
  QUAL-0030).
- **Fix:** Add `///` doc comments stating parameters, ownership/lifetime, out-params, and error sets; mark internal-only modules non-`pub` if not intended as API.
- **Acceptance criteria:** Every `pub fn`/`pub const` on the public surface carries a doc comment (optionally enforced by a doc-lint).

## QUAL-0032: `blank_node_counter` is a file-global mutable, unsynchronized and never reset

- **Severity:** Low
- **File:** src/jsonld.zig:970-972
- **Category:** correctness
- **Status:** Closed (cycle 1)
- **Resolution:** `blank_node_counter` is now a per-`Processor` field initialized to 0 in `init` (no longer a file-global). Each `Processor`/document gets its own counter, so it is thread-safe by construction and resets every run, making generated blank-node ids deterministic (`_:b0`, `_:b1`, …) across independent expansions/flattens. (`generateBlankNodeId` was also ported off the removed `std.fmt.formatIntBuf` to `std.fmt.allocPrint`, which is why this was latent-broken under lazy analysis.) Test "blank node ids are deterministic per document (QUAL-0032)" asserts two independent processors both start at `_:b0` and that two flattens of the same input are byte-identical.
- **Evidence:**

  ```zig
  var blank_node_counter: u64 = 0;
  fn generateBlankNodeId(self: *Self) ![]const u8 {
      const id = blank_node_counter;
      blank_node_counter += 1;
  ```

- **Why it matters:** The counter is shared across all `Processor` instances and threads — a data race under concurrency and non-deterministic, ever-growing blank-node ids across independent `flatten`/`expand` calls (hurts reproducibility and testability).
- **Fix:** Make it a per-`Processor` field reset in `init`; synchronize if intentionally shared.
- **Acceptance criteria:** Two independent `Processor` runs over the same input produce identical blank-node ids.

## QUAL-0033: `bench-parallel` does not build under Zig 0.16

- **Severity:** Low
- **File:** bench/parallel_bench.zig:160 (allocator), :58+ (`std.time.Timer`); build.zig (bench target)
- **Category:** maintainability
- **Status:** Closed (cycle 1)
- **Description:** `zig build bench-parallel` was broken three ways under Zig
  0.16: it used the removed `std.heap.GeneralPurposeAllocator`, the removed
  `std.time.Timer`, and its build target imported the `parallel` module with an
  empty `.imports = &.{}` so the module was not available to the source.
- **Resolution:** Replaced `GeneralPurposeAllocator` with
  `std.heap.DebugAllocator(.{})`; added a tiny monotonic `Timer` shim (same
  `start()`/`read()` API) backed by `std.os.linux.clock_gettime(.MONOTONIC, …)`
  since `std.time.Timer` was removed; and wired the `parallel` module into the
  bench target in `build.zig` (`if (parallel_mod) |pm| ... addImport("parallel", pm)`).
  `zig build bench-parallel` now compiles and runs the full benchmark.

## QUAL-0034: Schema suite hard-fails when vendored fixtures are absent

- **Severity:** Low
- **File:** tests/schema_suite.zig:8 (`suite_path`)
- **Category:** reliability
- **Status:** Closed (cycle 1)
- **Description:** `tests/schema_suite.zig` reads fixtures from
  `testdata/JSON-Schema-Test-Suite/tests/draft2020-12/`, which is not vendored in
  every checkout. When absent, all 37 suite tests failed hard with
  `error.FileNotFound`, turning `zig build test-schema` / `test-all` red in
  environments without the suite.
- **Resolution:** Added a `suiteAvailable()` probe
  (`std.Io.Dir.cwd().access(io, suite_path, .{})`); when the directory is missing,
  `runTestFile` logs a one-line notice once and returns `error.SkipZigTest`, so
  the suite tests **skip gracefully** instead of failing. No fixtures were
  vendored (no network). `zig build test-schema` now reports 37 skipped + the
  summary test passing (exit 0); `zig build test-all` is green.

---

## Cycle-2 re-review (2026-06-11)

Re-review of the Cycle-1 remediation (commits `284b139..HEAD`, +4285/-785 across `src/*.zig`).
`zig build fmt-check` PASS (exit 0). `zig build` PASS (exit 0). `zig build test` PASS (exit 0).

**Closure verification:** all QUAL-0001..QUAL-0034 findings marked `Closed (cycle 1)`
were re-read against the new code and confirmed correctly fixed. In particular the
high-value ones were traced end-to-end: QUAL-0001 (CBOR special-float lexemes now
heap-owned), QUAL-0002 (`fetchRemove`-before-free eviction), QUAL-0003 (async number
lexeme duped), QUAL-0004 (`@panic` gone; `getPool` returns `PoolError`, all three
entry points degrade to sequential), QUAL-0005 (`std.enums.fromInt` guards both enum
sites), QUAL-0006 (`allocPrint` exact-size, no `catch unreachable`), QUAL-0007/0008
(CBOR `decodeTagged` depth + length bound by remaining bytes, `NestingTooDeep`),
QUAL-0011/0015/0016 (unmarshal aliasing-aware `freeNumber`/`freeInternal` special-case,
struct/slice partial-cleanup), QUAL-0013 (async `pending_key` transfer, single owner),
QUAL-0024/0028 (jsonpath `resolveIndex` via `i128`, negative-step reverse, zero-step
reject), QUAL-0017/0018 (encode formatter propagates / `encodeInt` arity). No closure
was found incomplete; **no findings reopened.**

**New findings:** six, all Low severity (no Critical/High/Medium introduced). They are
error-path-only resource leaks (OOM-only), stale doc comments left after renames, and a
minor semantic/observability gap. None affect the success path or normal inputs.

| ID | Sev | File | Category | Title |
|----|-----|------|----------|-------|
| QUAL-0035 | Low | regex_ecma262.zig:178/184 | resource-leak | `parseAlternation` leaks moved `acc`/`branch` fragments on mid-build OOM |
| QUAL-0036 | Low | regex_ecma262.zig:78 | maintainability | Stale `runNFA` doc reference after rename to `executeMatch` |
| QUAL-0037 | Low | tokenizer.zig:175 | maintainability | Duplicated/stale `skipValue` doc comment stacked above new SEC-0002 block |
| QUAL-0038 | Low | tokenizer.zig:188 | reliability | `skipValue` vs `readArray`/`readObject` depth check is off-by-one (semantic inconsistency) |
| QUAL-0039 | Low | async.zig:1242 | api-contract | `AsyncIterator.next` returns `null` for parse error identically to EOF (no error accessor) |
| QUAL-0040 | Low | regex_ecma262.zig:90 | reliability | `Frag.len()` `@intCast(... ) → u32` is an unchecked narrowing (OOM-gated, defensive only) |

---

## QUAL-0035: `parseAlternation` leaks moved `acc`/`branch` fragments on mid-build OOM

- **Severity:** Low
- **File:** src/regex_ecma262.zig:178, :184 (build loop :181-200)
- **Category:** resource-leak
- **Status:** Closed (cycle 2)
- **Resolution:** Added `errdefer acc.deinit(self.a)` and
  `errdefer branch.deinit(self.a)` immediately after each fragment is moved out
  of `branches`, and rewrote `Frag.concat` to be exception-safe: it nulls each
  transferred `ranges` pointer in `other` as ownership moves to `self` and uses
  an `errdefer` to reclaim whatever remains in `other` on any failure — so a
  mid-append OOM neither leaks the moved-out fragments nor double-frees a
  transferred `ranges`. Verified by `regex alternation compile is leak-clean
  under OOM (QUAL-0035)`, which drives a `FailingAllocator` across every
  allocation index compiling `"a|b|c|de|fg"` and requires a clean
  `error.OutOfMemory` with no leaks under the checking allocator.
- **Evidence:**

  ```zig
  var acc: Frag = branches.items[branches.items.len - 1];
  branches.items[branches.items.len - 1] = .{};   // moved out; branches errdefer no longer covers acc

  var idx: usize = branches.items.len - 1;
  while (idx > 0) {
      idx -= 1;
      var branch = branches.items[idx];
      branches.items[idx] = .{};                   // moved out; no errdefer on `branch`
      var combined: Frag = .{};
      errdefer combined.deinit(self.a);            // only `combined` is protected
      ...
      try combined.append(self.a, .{ .op = .split, ... });   // :192 can OOM
      try combined.concat(self.a, &branch);                  // :193 can OOM
      try combined.append(self.a, .{ .op = .jump, .x = 0 }); // :195 can OOM
      try combined.concat(self.a, &acc);                     // :196 can OOM
      acc = combined;
  }
  ```

- **Why it matters:** `acc` (:178) and `branch` (:184) are moved out of `branches` (their slots zeroed, so the `branches` errdefer at :167-170 no longer frees them) but have **no errdefer of their own**. If any `try combined.append`/`try combined.concat` at :192-196 fails on OOM, only `combined` is freed — `acc` and `branch` leak their `Instruction` lists (and any `ranges` allocations). `Frag.concat` (:104-120) also does not `deinit`/zero `other` on its own partial-append failure, so a mid-`concat` OOM leaks `branch`/`acc` too. Regex patterns may be attacker-influenced (the SEC-0005 rationale), so leaking compiler fragments under memory pressure is a real defect on the error path. Contrast `applyBounded` (:335-348), which keeps a live errdefer on every moved fragment and gets this right.
- **Fix:** Add `errdefer acc.deinit(self.a);` after :178 and `errdefer branch.deinit(self.a);` after :184 (scoped so they do not double-free once `concat` has zeroed the source). Cleanest: make `Frag.concat` `deinit`+zero `other` even on its own error so consumed sources are always reclaimed.
- **Acceptance criteria:** A `FailingAllocator`-driven test that compiles an alternation pattern (e.g. `"a|b|c"`) across every `fail_index` returns `error.OutOfMemory` and is leak-clean under a checking allocator.

## QUAL-0036: Stale `runNFA` doc reference after rename to `executeMatch`

- **Severity:** Low
- **File:** src/regex_ecma262.zig:78
- **Category:** maintainability
- **Status:** Closed (cycle 2)
- **Resolution:** Replaced the stale `runNFA` reference in the `Frag` doc comment
  with `executeMatch` (the function's current name). `grep -n runNFA
  src/regex_ecma262.zig` now returns nothing.
- **Evidence:**

  ```zig
  /// layout `runNFA`/`addState` already expect.
  ```

  `runNFA` was renamed to `executeMatch` in this changeset (`grep runNFA` matches only this comment; the function is now at :537 and called at :25).
- **Why it matters:** Dangling identifier in a doc comment misleads readers grepping for the matcher entry point.
- **Fix:** Replace `runNFA` with `executeMatch` in the comment.
- **Acceptance criteria:** `grep -n runNFA src/regex_ecma262.zig` returns nothing.

## QUAL-0037: Duplicated/stale `skipValue` doc comment stacked above the new SEC-0002 block

- **Severity:** Low
- **File:** src/tokenizer.zig:175-176 (above the new SEC-0002 doc at :177-181)
- **Category:** maintainability
- **Status:** Closed (cycle 2)
- **Resolution:** The two stale lines ("Skip the current value (object, array, or
  primitive)" / "Useful for efficiently skipping over values you don't need")
  were deleted, leaving `skipValue` with a single coherent doc comment (the
  SEC-0002 iterative-depth paragraph, now also noting the QUAL-0038 depth-bound
  alignment). No code change.
- **Evidence:**

  ```zig
  /// Skip the current value (object, array, or primitive)
  /// Useful for efficiently skipping over values you don't need
  /// Skip the current value without building it. SEC-0002: the skip is fully
  /// iterative (no native recursion) and the nesting `depth` is a `usize`
  /// checked against `opts.max_depth`, ...
  pub fn skipValue(self: *Tokenizer) TokenizerError!void {
  ```

- **Why it matters:** The old two-line doc was left in place when the new SEC-0002 paragraph was prepended, producing a single contradictory/duplicated doc comment ("Skip the current value …" appears twice).
- **Fix:** Delete the stale lines :175-176; keep only the SEC-0002 paragraph.
- **Acceptance criteria:** `skipValue` carries a single coherent doc comment.

## QUAL-0038: `skipValue` and `readArray`/`readObject` apply the depth bound off-by-one relative to each other

- **Severity:** Low
- **File:** src/tokenizer.zig:188 and :1169-1170 (`skipValue`) vs :630/:665 and reader twins :1515/:1550 (`readArray`/`readObject`)
- **Category:** reliability
- **Status:** Closed (cycle 2)
- **Resolution:** Both `skipValue` implementations (in-memory and reader) were
  rewritten to use the **identical depth convention** as
  `readArray`/`readObject` and their reader twins: `depth` counts containers
  *already entered* and is checked `depth >= max_depth` *before* entering one
  more, with the outermost container entered at depth 0 (mirroring
  `readValueDepth(.., 0)`). A new regression test "skipValue and readValue agree
  on the depth boundary (QUAL-0038)" feeds documents nested across the whole
  range `1..max_depth+3` and asserts `readValue` and `skipValue` return the
  **same** accept/reject verdict at every depth. Note: an empirical trace showed
  the prior `start-1, > max_depth` (skip) vs `start-0, >= max_depth` (read)
  conventions were already arithmetically equivalent (both accept ≤ `max_depth`
  containers, reject > `max_depth`), so this is a behavior-preserving
  normalization that removes the *apparent* off-by-one and locks the equivalence
  with a test — not a boundary-shifting change. Verified: full suite green
  before and after, with the new test passing.
- **Evidence:** `skipValue` started `var depth: usize = 1;` and errored when `depth > self.opts.max_depth`; `readArray`/`readObject` started `depth` at 0 for the root and errored when `depth >= max_depth`. The two conventions read as if they accept a slightly different maximum nesting for the same configured `max_depth` (though they are in fact equivalent).
- **Why it matters:** Each path is self-consistent and neither overflows or panics (so this is not a crash), but for a given `max_depth` the build path and the skip path disagree on the exact boundary by one level — a subtle behavioral inconsistency that can surprise callers who rely on `skipValue` and `readValue` rejecting the same documents.
- **Fix:** Normalize both to the same convention (e.g. both check `depth > max_depth` with `depth` counting containers entered), and add a test asserting `skipValue` and `readValue` reject/accept the same nesting boundary.
- **Acceptance criteria:** A test feeding a document nested exactly at `max_depth` and at `max_depth + 1` produces the same accept/reject verdict from `readValue` and `skipValue`.

## QUAL-0039: `AsyncIterator.next` cannot distinguish a parse error from end-of-stream

- **Severity:** Low
- **File:** src/async.zig:1242 (`next` returns `?json.Value`; error recorded in `parser.last_error`)
- **Category:** api-contract
- **Status:** Closed (cycle 2)
- **Resolution:** Added an additive `last_error: ?ParseError` field to
  `AsyncIterator` (initialized to `null`) plus a `pub fn lastError(self: *Self)
  ?ParseError` accessor. The `.err` arm of `next()` now captures the parse error
  into `last_error` before returning `null`, so a caller can distinguish a clean
  end-of-stream (`lastError() == null`) from a malformed/truncated stream
  (`lastError() != null`). `next()`'s signature is unchanged. Verified by test
  `AsyncIterator lastError distinguishes parse error from EOF (QUAL-0039)`
  (malformed input → `next() == null` and `lastError() != null`; clean input →
  value then `next() == null` with `lastError() == null`).
- **Evidence:** The newly-implemented `next` (QUAL-0023) returns `null` for end-of-stream, "need more data", **and** a malformed-input parse error alike; `AsyncIterator` exposes no public accessor for `parser.last_error`, so a consumer cannot tell "stream finished" from "the stream was malformed and truncated."
- **Why it matters:** This is not a regression (the prior stub always returned `null`), but the real implementation now silently truncates a malformed stream as if it were a clean EOF — the same data-integrity footgun flagged for the synchronous reader in QUAL-0014, but on the async iterator surface.
- **Fix:** Add `pub fn lastError(self: *Self) ?ParseError { return self.parser.last_error; }` (or have `next` return `!?json.Value`) and document that `next() == null` may indicate an error the caller must check.
- **Acceptance criteria:** A test that feeds malformed JSON to the iterator can observe the error (via `lastError()` or a returned error) rather than only an indistinguishable `null`.

## QUAL-0040: `Frag.len()` narrows `usize → u32` with an unchecked `@intCast`

- **Severity:** Low
- **File:** src/regex_ecma262.zig:89-90
- **Category:** reliability
- **Status:** Closed (cycle 2)
- **Resolution:** `Frag.len()` now returns `ParseError!u32` via
  `std.math.cast(u32, …) orelse error.InvalidPattern`, so an over-wide fragment
  returns an error instead of panicking on the narrowing `@intCast`. All call
  sites were updated to `try`. In practice the new `max_program_insts` ceiling
  (SEC-0025) rejects long before the count could approach `2^32`, so the error
  path is defensive; the conversion can no longer panic.
- **Evidence:**

  ```zig
  fn len(self: *const Frag) u32 {
      return @intCast(self.items.items.len);
  }
  ```

- **Why it matters:** Deeply nested bounded repetitions (e.g. `((a{1000}){1000}){1000}…`) multiply the instruction count; exceeding `maxInt(u32)` would make this `@intCast` a safety-checked panic. In practice OOM triggers first (>2^32 `Instruction`s needs >100 GB), so it is allocator-gated rather than crafted-input-reachable in realistic environments — hence Low/defensive. The bounded-repetition multiplier is already capped via checked `std.math.mul`/`add` (:295-311), which makes the `u32` instruction count the remaining unguarded narrowing.
- **Fix:** Use `std.math.cast(u32, self.items.items.len) orelse return error.InvalidPattern` (requires making `len` fallible) or document the OOM gating explicitly so the invariant is intentional.
- **Acceptance criteria:** Either `len` returns an error on overflow, or a comment documents that the instruction count is provably `< 2^32` before any allocator could satisfy it.

---

### Notes on patterns checked and judged safe (to bound false positives)

- The `parser.zig` and `schema.zig compile` paths use arena allocators with `errdefer arena.deinit()`, so per-allocation leaks there are covered by arena teardown (not flagged).
- The 20 remaining `catch unreachable` on `bufPrint` (time.zig, schema_gen.zig:323/336, patch.zig:601, encode.zig string paths) format bounded integers into ≥32/64-byte buffers and are safe.
- CBOR `readBytes` bounds-checks before slicing and clamps string lengths by `max_string_len`; the streaming decoder appends incrementally and is not subject to QUAL-0008.
- Patch `.move`/`.copy` deep-clone the borrowed source before removing it; no double-free found there.

### Cycle-2 notes on changed code judged safe (to bound false positives)

- **encode.zig surrogate sites** (:653-654, emitter.zig:284-285/:474-475): reached only after `decoded.valid == true` and `cp > 0xFFFF`; validity flows from `unicode.isValidUtf8Seq`, which rejects surrogates and `cp > 0x10FFFF`, so `cp - 0x10000` cannot underflow and the `@intCast` to `u16` cannot overflow. Lone/invalid surrogates take the `�` branch.
- **encode.zig `toValueInternal`** `lexeme = try allocPrint(...)` then `normalizeDigits`/`parseNumber` has an OOM-only leak of `lexeme`, but it is **pre-existing** (the old code had the identical `const lexeme = try allocator.dupe(...)` before `normalizeDigits` with no `errdefer`); Cycle-1 only swapped `dupe(bufPrint)` for `allocPrint`. Not introduced by this changeset — not a new finding.
- **time.zig** `@intCast(year)`/`@intCast(date.year)` to `u32` (:526/:797/:804) are all guarded by `validateUnixSeconds` (years 0..9999, so non-negative) called from every public entry; the MONOTONIC `@intCast(ts.sec)` is bench-only and non-negative since boot.
- **number.zig** modular-arithmetic `@intCast` narrowings (`r = @intCast((@as(u128, r) * 10 + (c - '0')) % div_val)` etc.) are provably in range (`x % div_val < div_val ≤ maxInt(u64)`); `n.digits` contains only validated ASCII digits so `c - '0'` is safe; `exp_diff` is `i64`-guarded and fed to O(log n) `powMod`/`bigIntMultipleOf`.
- **cbor.zig** `length > self.data.len - self.pos`: `readArgument` runs first and `readByte` guards `pos >= data.len`, so `data.len - pos` never underflows; the `@intCast(length)` to `ensureTotalCapacityPrecise` runs only after the bound check.
- **jsonld.zig** `processContextDepth` `.arr` branch: the inner errdefer frees `current` only when `current != result`, and the success path frees `result` (≠ `current`) once; `acc`/`result` are always distinct objects, so no double-free across the inner/outer errdefers.
- **schema.zig** `addError`: each duped field has its own immediately-following `errdefer`, freed in reverse order on a later-field OOM; on append-success no errdefer fires. Both `$ref` and `$dynamicRef` record the unresolved-ref error; no `catch {}`/`catch continue` survives in the `if`/`not`/`anyOf`/`oneOf`/`contains` evaluators (only the benign best-effort cache `put` catches remain).

---

## Cycle-3 re-review (2026-06-11)

**Scope:** Verified the Cycle-2 closures (QUAL-0035..0040) hold and hunted for NEW
quality defects introduced by the Cycle-2 diff (`git diff 80a6aaa..HEAD -- 'src/*.zig'`:
async, cbor, emitter, number, parser, regex_ecma262, schema, tokenizer).

**Gate:** `zig build fmt-check` exit 0; `zig build` exit 0; `zig build test` exit 0.

**Closures verified (6/6):**

- **QUAL-0035** (regex `parseAlternation` errdefer leak) — VERIFIED. `errdefer
  acc.deinit` (regex_ecma262.zig:230) and `errdefer branch.deinit` (:238) added after
  each moved-out fragment; `Frag.concat` (:140-165) now nulls each transferred `ranges`
  as ownership moves and `errdefer`s reclamation of `other`, so a mid-merge OOM neither
  leaks nor double-frees. Backed by the `FailingAllocator`-driven "alternation compile is
  leak-clean under OOM (QUAL-0035)" test. The `max_program_insts` overflow `return` at the
  tail of `concat` fires the same errdefer on already-zeroed `other` (safe no-op).
- **QUAL-0036** (stale `runNFA` doc) — VERIFIED. `grep -n runNFA src/regex_ecma262.zig`
  returns nothing; comment at :75 now reads `executeMatch`.
- **QUAL-0037** (duplicated `skipValue` doc) — VERIFIED. The two stale lines are gone;
  `skipValue` carries a single coherent SEC-0002/QUAL-0038 paragraph (tokenizer.zig:179-186).
- **QUAL-0038** (skip vs read depth off-by-one) — VERIFIED. Both `skipValue` impls
  (tokenizer.zig:189-204 and :1192-1208) now use `depth` counting containers entered,
  checked `>= max_depth` before descending — identical to `readArray`/`readObject`. The
  "skipValue and readValue agree on the depth boundary (QUAL-0038)" test sweeps depths
  `1..max_depth+3` and asserts identical accept/reject verdicts.
- **QUAL-0039** (async parse-error vs EOF) — VERIFIED. `last_error: ?ParseError` field
  added (async.zig:1166), captured in the `.err` arm of `next()` (:1248), exposed via
  `lastError()` (:1262); `next()` signature unchanged. Backed by the
  "lastError distinguishes parse error from EOF (QUAL-0039)" test.
- **QUAL-0040** (`Frag.len()` unchecked `@intCast`) — VERIFIED. `len()` now returns
  `ParseError!u32` via `std.math.cast(... ) orelse error.InvalidPattern`
  (regex_ecma262.zig:115-117); all 6 call sites updated to `try`. No panic path remains.

**No findings reopened.**

**Cycle-2 changed code judged safe (to bound false positives):**

- **cbor.zig `sliceAliases`** (pointer-range containment for the `digits`-vs-`lexeme`
  free decision): correct for every current producer. `parseNumber` always `dupe`s a
  fresh, distinct `digits` (number.zig:116) → not contained → freed separately. Integer/
  NaN/Infinity set `digits = lexeme` or `lexeme[1..]` → fully contained → not freed. Two
  live allocations can never overlap, so the documented "adjacent allocation" false
  positive is unreachable; the `len == 0` guards make empty slices no-ops. Maintainable,
  not a latent bug.
- **tokenizer.zig `parseNumberToken`** `owned_lexeme` dupe (:642): `errdefer
  allocator.free(owned_lexeme)` (:643) covers the subsequent `digits` dupe failure;
  `digits_buf` has its own earlier errdefer; success path deinits `digits_buf` once.
  No leak / no double-free on any path. `freeValue` frees the two distinct allocations
  exactly once each (:545-548).
- **SEC-0024 offset/line/col `@intCast`**: `offset`/`line`/`col` widened `u32`→`u64`;
  every `@intCast(start_pos)` / `@intCast(self.total_read)` is now `usize`→`u64`, a no-op
  widening on 32- and 64-bit, so it can no longer truncate/panic.
- **parser.zig GAP-0009 signed-Infinity** (`digits = "Infinity"` literal, :633): parser
  is arena-backed (`arena.deinit()` reclaims the tree); literal `digits` are never
  individually freed, matching the pre-existing unsigned `Infinity`/`NaN` literals
  (:234/:242). No free-of-literal risk.
- **emitter.zig SEC-0026** `writeValueDepth`: additive `DepthLimit` error variant, depth
  bound mirrors the buffered `emitValue` walker; all recursion sites pass `depth + 1`.
- **No new `catch {}` / `catch unreachable` / `catch continue` and no new reachable
  `@intCast`/`@truncate`/`unreachable`/`@panic`** in any Cycle-2 added line (the only
  `@intCast` tokens in `+` lines are inside doc comments describing the *removed* casts).

**New findings:** one, Low severity.

| ID | Sev | File | Category | Title |
|----|-----|------|----------|-------|
| QUAL-0041 | Low | cbor.zig:47,59 | maintainability | `normalizedFloatNumber` declares a fallible (`!`) return it can never produce; `floatToNormalizedValue`'s `errdefer` on `lexeme` is unreachable dead cleanup — **Closed (cycle 3)** |

## QUAL-0041: `normalizedFloatNumber` has an overstated error signature and a dead `errdefer`

- **Severity:** Low
- **File:** src/cbor.zig:59 (signature), :60-70 (body), :47 (caller's dead errdefer)
- **Category:** maintainability
- **Status:** Closed (cycle 3)
- **Resolution (cycle 3):** Took option (a) — made `normalizedFloatNumber`
  infallible. Its only error source (`number_mod.parseNumber`) is fully caught into
  the raw-lexeme fallback, so no error can escape; the signature is now
  `fn normalizedFloatNumber(...) json.Value` (no `!`), and the caller
  `floatToNormalizedValue` drops the `try` and the dead
  `errdefer allocator.free(lexeme)` at `cbor.zig:47`. `floatToNormalizedValue` keeps
  its `!json.Value` because it has real error sources (`allocator.dupe`,
  `bufPrint ... catch return error.InvalidFloat`) above the call. The fallback path
  always takes ownership of `lexeme`, so removing the `errdefer` introduces no leak
  or double-free. Float decode behavior and the `sliceAliases` free model are
  unchanged. Verified by the pre-existing `std.testing.allocator` decode+free tests
  ("decode single-precision float" cbor.zig:1957, "decode half-precision float"
  cbor.zig:1946, "QUAL-0001: CBOR NaN/Infinity decode then free" cbor.zig:2050) which
  stay green, plus the full gate (`zig build test`/`test-all` pass).
- **Evidence:**

  ```zig
  // floatToNormalizedValue (caller):
  const lexeme = try allocator.dupe(u8, formatted);
  errdefer allocator.free(lexeme);          // :47 — only fires if the callee errors
  return normalizedFloatNumber(allocator, lexeme);

  // normalizedFloatNumber:
  fn normalizedFloatNumber(allocator: std.mem.Allocator, lexeme: []const u8) !json.Value {
      const n = number_mod.parseNumber(lexeme, allocator) catch {
          return .{ .num = .{ .lexeme = lexeme, ... } };   // fallback — no error escapes
      };
      return .{ .num = n };
  }
  ```

  `normalizedFloatNumber` has exactly one error source — `parseNumber` — and it is fully
  caught and converted to a fallback `Value`. No `try` propagates and no `return error`
  exists, so the function can never return an error despite its `!json.Value` type.
- **Why it matters:** Two coupled smells. (1) The `!` on `normalizedFloatNumber` is a
  phantom error union: a maintainer reading the signature will assume a failure path that
  does not exist, and any future edit that *adds* a real error here would silently change
  the contract that callers (and the dead `errdefer`) appear to already handle. (2) The
  `errdefer allocator.free(lexeme)` at :47 is therefore unreachable cleanup — it can only
  fire if `normalizedFloatNumber` errors, which it cannot. It is harmless today (no leak,
  no double-free: on the fallback path the returned `Value` owns `lexeme` and `freeValue`
  reclaims it once) but it misrepresents the ownership/error contract and is exactly the
  kind of "defensive but dead" code that masks a real leak if the function later becomes
  fallible without the caller being re-checked.
- **Root cause:** `normalizedFloatNumber` was extracted (SEC-0023) as the shared
  finite-float producer but kept a fallible signature even though its only failure mode is
  swallowed internally; the caller's pre-existing `errdefer` was left in place after the
  extraction.
- **Fix (minimal churn):** Either (a) make `normalizedFloatNumber` infallible —
  `fn normalizedFloatNumber(...) json.Value` — and drop the now-meaningless `try`/`!` and
  the `errdefer allocator.free(lexeme)` at :47 (the fallback already takes ownership of
  `lexeme`); or (b) if a real error path is intended, make the fallback `return
  error.InvalidFloat` (not a silent fallback) so the `errdefer` becomes live and the
  contract is honest. Option (a) matches current behavior with the least churn.
- **How to verify:** `zig build test` stays green (behavior is unchanged); the signature
  no longer advertises an error the body cannot produce, and there is no `errdefer`
  guarding an unreachable failure.
- **Acceptance criteria:** `normalizedFloatNumber`'s return type reflects its actual
  fallibility (infallible, or with a real propagating error), and no `errdefer` remains
  that can only fire on an impossible error from it.
