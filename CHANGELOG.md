# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- JSON Schema patterns, validation limits, and JSON-LD contexts, flattening
  and N-Quads output follow their specifications more closely (SONNY-8483).
  `validate` can return `RegexLimit` and, when the new option
  `max_validation_steps` is used up, `ValidationLimit`. JSON-LD has the new
  errors `InvalidIri`,
  `InvalidBlankNodeLabel`, `ProcessingLimitExceeded`,
  `ProtectedTermRedefinition`, `InvalidContextNullification` and
  `InvalidProtectedValue`, the option `max_operations`, and
  `RemoteContextLoader.releaseEvicted`.
- `compileSchema` applies `max_schema_bytes` and the new option
  `max_schema_work` to a schema with its external schemas, whose number the
  new option `max_external_schemas` limits. A schema above a limit fails with
  `ErrorCode.SchemaLimit` (SONNY-8483).
- `RemoteContextLoader` has the new field `max_retained_bytes`;
  `preloadContext` can return `CacheLimitExceeded` (SONNY-8483).
- A pattern with a quantifier that follows nothing, such as `{2}`, is invalid
  (SONNY-8483).
- JSON pointers in `$ref` can have names of any length (SONNY-8483).
- A `$ref` or `$dynamicRef` that leads to no schema fails to compile with
  `ErrorCode.RefUnresolved`. `$recursiveRef`, which draft 2020-12 does not
  have, does as well (SONNY-8483).
- A remote JSON-LD context is the `@context` of its document. A document
  without one fails with `InvalidRemoteContext` (SONNY-8483).
- JSON-LD contexts with scoped contexts or `@propagate` fail with
  `ScopedContextNotSupported` (SONNY-8483).
- `ldToNQuads` writes types, languages, datatypes, lists and named graphs. A
  document it cannot convert fails with `NQuadsUnsupported`, a context whose
  terms depend on themselves with `CyclicIriMapping` (SONNY-8483).
- Decoding strings with escapes needs less memory (SONNY-8483).
- The budget of `ldToNQuads` covers language tags (SONNY-8483).
- `AsyncParser`, `AsyncIterator` and `parseAsync` buffer their input and parse
  it with the parser of `json.parse`, so that both accept the same documents
  within their limits.
  `AsyncParseOptions` has the new fields `max_bytes` and `max_nodes`, with the
  defaults of `ParseOptions` (SONNY-8483).
- Identifiers and references under `patternProperties` are resolved like those
  under other keywords (SONNY-8483).
- A `type` with an unknown or repeated name fails to compile with
  `ErrorCode.SchemaInvalid` (SONNY-8483).
- `compileSchema` resolves each reference once; validation does not resolve any
  (SONNY-8483).
- The budget of `ldFrame` covers values that do not match (SONNY-8483).
- A schema in which two different subschemas have the same URI or anchor fails to
  compile with `ErrorCode.SchemaInvalid` (SONNY-8483).
- `$dynamicRef` follows the dynamic scope of draft 2020-12 (SONNY-8483).
- `ReaderTokenizer` returns `IoError` when its reader fails, and limits the length
  of numbers with `max_string_len` (SONNY-8483).
- Numbers compare by value whatever module made them, but all exponents beyond
  the range of an `i32` count as the same one. `NaN` and infinities are no
  integers, fail every numeric keyword of a schema, and are not valid as one
  (SONNY-8483).
- `validate` returns `DepthLimit` when `max_ref_depth` is exceeded instead of an
  invalid report, and can return `RefUnresolved`. A pattern above a limit of the
  engine fails to compile with `ErrorCode.SchemaLimit`, and `regex_max_steps`
  applies to every 256 bytes of a string (SONNY-8483).
- Large objects are read in time linear in their members, whatever their names
  (SONNY-8483).
- `readValue` and `readValueFromReader` refuse trailing commas and repeated names,
  `skipValue` mismatched brackets, and JSON5 a comment that does not end.
  `parseJsonl` and its iterator return `OutOfMemory`. Integer keywords of a schema can exceed 64 bits; a `multipleOf`
  with more digits than that fails with `ErrorCode.SchemaLimit` (SONNY-8483).
- `ldExpand` expands types, identifiers and compact IRIs in the order of the
  JSON-LD algorithm, and applies the types and languages of terms. What it does
  not support fails with the new error `ExpansionUnsupported` (SONNY-8483).
- A relative URL of a remote JSON-LD context is resolved against the document it
  is in. Without a base it fails with `InvalidIri` (SONNY-8483).
- The examples in `docs/EXAMPLES.md` compile, which `zig build test-examples`
  checks (SONNY-8483).
- `compileSchema` fails with `ErrorCode.SchemaInvalid` for keywords whose value
  has the wrong type, for counts that are negative or no integers, and for a
  `multipleOf` that is not above zero (SONNY-8483).
- `ldExpand` and the functions based on it drop members whose names are neither
  terms nor IRIs. A JSON-LD context with a value of the wrong type fails with
  `ExpansionUnsupported` (SONNY-8483).
- `AsyncParser.tryRecover` limits the errors in one document: to 64 in one of
  256 KiB or more, and to more in a smaller one (SONNY-8483).
- `unevaluatedProperties` and `unevaluatedItems` take into account what
  subschemas for the same value have evaluated, and nothing else (SONNY-8483).
- `max_validation_steps` accounts for the length of all numbers that are
  compared (SONNY-8483).
- `AsyncParser.tryRecover` removes the whole object member with an error,
  including its name, or the whole array item (SONNY-8483).
- `ldFlatten` sorts nodes by their identifiers. `ldCompact` prefers the
  shortest term or prefix, then the lexicographically least. `compileSchema`
  fetches external schemas in the order of the references (SONNY-8483).
- In JSON5, a number with a leading plus sign equals the number without it
  (SONNY-8483).
- `compileSchema` asks the resolver for every URI that the schema itself does not
  define (SONNY-8483).
- `max_operations` accounts for the prefixes that compaction tries
  (SONNY-8483).
- Line and column numbers stop at the largest `u32` (SONNY-8483).
- `ReaderTokenizer` reads only when it has used all input that has arrived,
  including what its reader has buffered (SONNY-8483).
- `compileSchema` fails with the new `ErrorCode.ResolverFailed` if the resolver
  returns an error other than `error.NotFound`. A schema that an external schema
  contains is used only for references of that schema and of those that refer to
  it (SONNY-8483).
- `ldCompact` no longer uses a compact IRI or an IRI as a key if the context
  defines it as a term with another meaning (SONNY-8483).
- `validate` checks the formats date-time, date, time, email, hostname, ipv4,
  ipv6, uri, uri-reference, uuid and regex. With `format_assertion`,
  which is the default, `compileSchema` fails with the new
  `ErrorCode.UnknownFormat` for every other format that is not in
  `custom_formats`; `SchemaOptions.ignore_unknown_formats` accepts them. The new
  `error.UnknownFormat` of `validate` is for a schema compiled with other options
  (SONNY-8483).
- A compiled schema no longer refers to the document it was compiled from
  (SONNY-8483).
- Objects with repeated names are equal only if both have the same values for
  each name, in the same order (SONNY-8483).
- Exponents of numbers are exact up to 2147483646 instead of 1000000000. For
  numbers beyond that, `compileSchema` and `validate` report a limit where they
  could only guess the result (SONNY-8483).
- `compileSchema` refuses the keyword `dependencies` and a `$schema` of another
  draft of JSON Schema than 2020-12 (SONNY-8483).
- `ldFrame` selects nodes by `@id`, and by every single one of their types
  (SONNY-8483).
- `Tokenizer` and `ReaderTokenizer` keep returning their first error
  (SONNY-8483).
- `Tokenizer` and `ReaderTokenizer` accept a byte order mark at the start of the
  input, like `json.parse` (SONNY-8483).
- `AsyncParser.tryRecover` records an error only if it recovers, and does not
  recover from an exceeded limit (SONNY-8483).
- `AsyncIterator.next` returns `error.ParseFailed` for invalid input, rather than
  null as at the end (SONNY-8483).
- `max_validation_steps` accounts for the exponents of numbers that `multipleOf`
  divides (SONNY-8483).
- `ldToNQuads` writes numbers whose digits are not normalized (SONNY-8483).
- `cborEncode` writes every integer that CBOR can represent as an integer
  (SONNY-8483).
- Numbers from `cborDecode` are normalized like parsed ones, for floats of any
  size. NaN and the infinities fail with `InvalidFloat`, or become null with the
  new option `non_finite_as_null` (SONNY-8483).
- `Timestamp` and `parseTimestamp` read the whole text, and accept only existing
  dates in the years 0000 to 9999 of UTC. A time zone is required where the
  format has one. Writing a timestamp outside these years fails with
  `TimestampOutOfRange` (SONNY-8483).
- `cborDecode` takes memory only for items that are there, and limits their
  number with the new option `max_nodes`; more fail with `NodeLimit`
  (SONNY-8483).
- JSON Patch changes one copy of the document in place. `ApplyOptions` for the
  new `patch_mod.applyWithOptions` limits what the operations may add and
  their work; a patch above a limit fails with `LimitExceeded`. `add`, `copy`
  and `move` replace a member of the root object, `replace` works with the path
  `""`, and array indexes are digits without leading zeros (SONNY-8483).
- JSON Merge Patch does not add nested `null` values, and its time grows with
  the size of the patch and the document (SONNY-8483).
- `diffPatch` compares numbers by value (SONNY-8483).
- JSONPath expressions are parsed before the query, so that syntax errors do
  not depend on the document. `$` is only valid at the start, and a path can
  have 256 segments. All selectors work after `..` and in lists, slices can
  have negative steps, a backslash escapes quotes in names, and filters compare
  numbers exactly (SONNY-8483).
- Fractions of a second in timestamps are written in the right place, also
  before 1970 (SONNY-8483).
- The CBOR `StreamingDecoder` buffers an item until it is complete and decodes
  it like `Decoder`. The new option `max_item_len` limits the buffered item; a
  longer one fails with `ItemTooLong` (SONNY-8483).
- Decoding a CBOR map that ends after a key frees the key (SONNY-8483).
- CBOR decoding joins the chunks of a byte string before it encodes them, and
  refuses integers and tags of indefinite length. `cborDecode` fails with
  `TrailingData` if data follows the item. Equal names in a map fail with
  `DuplicateKey` unless the new option `unique_keys` is false. `writeBreak`
  writes a break code, and diagnostic notation escapes names (SONNY-8483).
- `toUnix`, `toUnixMs`, `toSeconds` and `toMs` return the nearest `i64`, and
  `Duration.fromIso8601` reads negative durations (SONNY-8483).
- `UnixTimestamp` and `UnixTimestampMs` give normalized numbers (SONNY-8483).
- All writers write numbers as JSON, whatever notation they were read in; NaN
  and the infinities in a `Value` fail with `InvalidNumber`. Invalid UTF-8 in
  strings is written as U+FFFD (SONNY-8483).
- `toValue` copies a `Value` as it is, calls `jsonMarshal`, applies all field
  options and normalizes integers, so that its result equals the parsed output
  of `encode` (SONNY-8483).
- `unmarshal` copies any JSON value into fields of type `Value` and numbers into
  fields of type `Number` (SONNY-8483).
- `toValue` converts enum values without a name to their integer, as `encode`
  does (SONNY-8483).
- `UnmarshalErrorInfo.found` is a copy that stays valid after the document is
  freed. Free `path` and `found` with the new `UnmarshalErrorInfo.deinit`
  (SONNY-8483).
- Inline fields get their default values, and a required field of an inline
  struct that is missing fails with `MissingField`. `unmarshalWithInfo` fills
  fields with the option `unknown`, and `free` frees them. If several members
  match a field, the last one counts (SONNY-8483).
- `unmarshal` reads integers in any notation, such as `1.0`, and fails for
  numbers that are too large for the float type (SONNY-8483).
- Parallel functions that are called from a predicate of a parallel function work
  sequentially (SONNY-8483).
- JSON Pointers can address members with the name `""`, and array indexes with a
  sign or a leading zero are not found (SONNY-8483).
- `encode` with `deterministic` always sorts `json.Value` objects, and
  `use_fmt_formatter` no longer cuts long text. `encodeToWriter` needs an
  allocator for both, see `EncodeOptions.scratch_allocator` (SONNY-8483).
- The streaming encoder returns `InvalidState` for a value without a key in an
  object, a key without a value and a second value at the top level
  (SONNY-8483).
- `debugReport` writes control characters from the instance as `\uXXXX`
  (SONNY-8483).
- `generateSchema` describes tagged unions as objects with the variant as their
  member, which is what `encode` writes, and supports integers of any size
  (SONNY-8483).
- The unit tests build with `-Dthread-pool=false`; `json.parallel` is empty in
  that build (SONNY-8483).
- The `test` operation of JSON Patch compares as `validate` does, and `diff`
  handles repeated names and numbers with huge exponents (SONNY-8483).
- JSONPath queries count the length of the names, strings and numbers that they
  compare (SONNY-8483).
- `cborEncode` fails with `InvalidFloat` for a number that is too large for a
  float (SONNY-8483).
- `encode` accepts values with the nesting that the parser accepts
  (SONNY-8483).

## [0.1.23] - 2026-12-21

### Changed

- Align uri v0.1.18, thread-pool v0.2.12 for Geode (SONNY-6477).

### Fixed

- JSON and JSON5 number parsing now propagates allocation failures while
  building the digit buffer. Typed callers receive `OutOfMemory` or the
  detailed `out_of_memory` result (SONNY-2449).

## [0.1.22] - 2026-12-18

### Fixed

- Async parsing combines escaped UTF-16 surrogate pairs and counts the decoded
  bytes against the string limit. JSON5 accepts hexadecimal escapes in either
  style of quoted string. Strict JSON continues to reject them (SONNY-2780).
- Typed decoding preserves borrowed defaults and reports allocation failures.
  Callers with exhaustive switches on `UnmarshalErrorKind` must handle
  `.out_of_memory`. Encoding releases partially built values on error (SONNY-2449).

## [0.1.21] - 2026-11-15

### Changed

- uri v0.1.15 -> v0.1.17 and thread-pool v0.2.9 -> v0.2.11, so json and its
  consumers resolve a single thread-pool (SONNY-6630).

## [0.1.19] - 2026-10-11

### Changed

- uri v0.1.15 and thread-pool v0.2.8 (single thread-pool in the graph).

## [0.1.7] - 2026-06-12

Reconciles a parallel remediation branch onto the v0.1.6 release, adding
improvements that v0.1.6 did not include. No public API removed (additive only:
`ValidationReport.deinit`).

### Added

- **ECMA-262 regex now supports alternation `|` and grouping `()`** — the engine
  was rewritten as a Pike NFA, replacing the previous fail-closed subset that
  rejected such patterns with `error.UnsupportedPattern`. JSON Schema
  `pattern`/`patternProperties` with alternation/grouping now validate
  correctly. Bounded repetition, a total-instruction cap, a parser depth bound,
  and a global step budget guard against compile-time blow-up and ReDoS. Groups
  are non-capturing (capture-group extraction remains deferred — not required by
  `pattern` validation).
- SIMD whitespace/string scanners wired into the strict parser hot path, plus a
  no-escape string fast-path and small-object linear key dedup
  (~44–52% higher string/object parse throughput).
- `examples/build.zig.zon` and Zig 0.16-migrated example sources so
  `cd examples && zig build` works (the examples were previously unbuildable).
- `ValidationReport.deinit(allocator)` convenience for freeing a report.

### Changed

- Regex `match` no longer takes an allocator (uses on-stack scratch with a heap
  fallback); schema `pattern` call-sites updated accordingly.
- Documentation reconciled to the implemented state: ROADMAP/API/gap-analysis no
  longer disclose regex alternation/grouping or SIMD-in-parser as unimplemented;
  a consolidated "Deferred / Accepted by Design" section in `docs/GAP_ANALYSIS.md`
  records CBOR tag round-trip, regex capture extraction, JSONPath function
  extensions, micro-perf items, and the inert no-network JSON-LD loader.

## [0.1.6] - 2026-06-11

Security, correctness, and robustness hardening across the whole library, from an
iterative application-security review plus a code-quality/performance/gap audit
(converged after five review passes; test count 305 → 466, green in Debug,
ReleaseSafe, ReleaseFast, and ReleaseSmall).

### Security / robustness (untrusted input)

- Fixed numerous process-aborting crashes reachable from a few bytes of untrusted
  input: number-exponent `i32` overflow on the primary parse path, the streaming
  tokenizer's exponent overflow, `Duration.fromIso8601` `@intFromFloat(inf)`,
  JSONPath `minInt(i64)` index negation, `isMultipleOf` `u64` overflow, the CBOR
  array/map length-prefix OOM, CBOR tag-chain / nested-indefinite-string stack
  overflow, and an `@enumFromInt` abort when unmarshaling out-of-range enum values.
- Fixed memory-safety bugs: a regex quantified-char-class double-free, OOM-path
  double-frees in JSON Patch, a `RemoteContextLoader` use-after-free, and many
  error-path leaks (CBOR, tokenizer, unmarshal, JSON-LD) that previously leaked
  partially-built values.
- Bounded previously-unbounded work: recursion-depth limits enforced in the
  streaming tokenizer, JSON-LD processor (plus `@context` cycle detection), the
  serializers, and the schema compiler/validator; a per-query node-visit budget
  for JSONPath recursive descent; CBOR length caps; and a regex compile-size cap.
- Closed validation bypasses: schema `$ref` depth-exceed and unknown JSONPath
  filter predicates now fail closed; the regex engine returns
  `error.UnsupportedPattern` for groups/alternation instead of silently
  mis-compiling them.
- The streaming tokenizer now validates UTF-8 (rejecting overlong encodings and
  surrogates), closing a parser-differential with the slice parser.

### Fixed (correctness)

- The streaming tokenizer parsed fractional numbers incorrectly (`1.5` decoded as
  `0.1`); all number paths now route through the canonical `number.parseNumber`.
- `parseIntKeyword` honors the decimal exponent (`1e2` → 100); the parallel batch
  helpers no longer drop a tail of up to 63 elements (which returned uninitialized
  memory and wrong sums).

### Changed

- `minimum_zig_version` aligned to `0.16.0`; dependencies bumped to `uri` v0.1.6
  and `thread-pool` v0.2.5.
- The internal dead `uri` module was removed; `json.uri_mod` now re-exports the
  external `uri` dependency the validator actually uses.
- Documentation now accurately describes the SIMD primitives as opt-in (not wired
  into the default scalar parser) and discloses that regex alternation/grouping
  and the JSONPath function extensions are not implemented.

## [0.1.0] - 2026-01-24

Initial public release under Apache-2.0 license.

### Added

- Merge request template for contributions
- Issue templates for bug reports, features, and questions

#### Core Features
- RFC 8259 compliant JSON parsing with proper error handling
- JSON Schema 2020-12 validation with ECMA-262 regex support
- Type-safe encoding of any Zig type to JSON with comptime reflection
- JSON Pointer (RFC 6901) support
- Streaming/writer-based API for memory-efficient encoding
- Pretty printing with configurable indentation and formatting
- Normalized numbers with exact decimal representation
- Full UTF-8 and Unicode surrogate pair handling
- Zero external dependencies - pure Zig implementation

#### High-Priority Features (#7-#11)
- JSON to Zig type unmarshaling
- Streaming tokenizer
- Custom marshaler interface
- Struct field tags support
- Time/Duration type support

#### Medium-Priority Features (#12-#16)
- Error location tracking with line/column information
- Duplicate key detection options
- Comment handling (strip/preserve modes)
- Trailing comma tolerance
- Maximum depth limits for parsing

#### Streaming & Enhanced Features (#19-#21)
- Streaming JSON APIs
- Enhanced unknown field capture
- Event-based parsing interface

#### Extended Format Support (#22-#27)
- JSON5 parsing support
- JSON Patch (RFC 6902) operations
- JSON Lines (JSONL) streaming format
- Automatic JSON Schema generation from Zig types
- Custom format extensions

#### Advanced Features (#28-#36)
- JSONPath query language support
- Custom time format parsing
- Reader-based tokenizer
- JSON diff and comparison utilities
- Schema compilation caching
- SIMD-accelerated parsing (where supported)
- Async/concurrent parsing support
- JSON-LD linked data support
- CBOR binary encoding

#### Documentation
- Comprehensive API documentation
- Getting started guide
- Usage examples and recipes
- Feature roadmap

#### CI/CD
- GitLab CI pipeline with DevNW CI Catalog components
- Secret Detection integration
- Advanced SAST and Dependency Scanning
- SBOM generation
- Code coverage support
- Multi-platform testing (Linux, macOS, Windows, FreeBSD, NetBSD)

### Fixed
- Invalid .neon feature check for AArch64 architecture
- Dynamic ref handling in schema validation
- URI dependency support for schema references
- Various test case corrections

### Changed
- Removed 'zig' prefix from library name for cleaner imports
- Updated README to reflect correct library naming
- Updated CI catalog components to v1.7.1
- Updated uri dependency to use GitLab archive URL

## [0.0.1] - 2025-12-30

Initial development release.

### Added
- Initial JSON parser implementation
- Basic encoding functionality
- Round-trip parsing and encoding tests
- URI support for schema references
- GitLab CI configuration with SAST and Secret Detection

[Unreleased]: https://gitlab.com/devnw/zig/json/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/json/-/compare/v0.0.1...v0.1.0
[0.0.1]: https://gitlab.com/devnw/zig/json/-/releases/v0.0.1
