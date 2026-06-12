# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.5] - 2026-06-12

Security, correctness, and robustness release. Resolves a full multi-cycle
defensive audit (security + quality + performance + requirements-gap, plus an
OWASP-2025 appsec pass) run to convergence — ~70 findings closed. The audit
trail lives in `SECURITY_GAP_ANALYSIS.md`, `QUALITY_GAP_ANALYSIS.md`,
`PERF_GAP_ANALYSIS.md`, `GAP_ANALYSIS.md`, and `APPSEC_REVIEW.md`. No public API
was removed (changes are additive: new error variants, depth-limit constants,
and a `ValidationReport.deinit`).

### Security
- **Memory-safety fixes (untrusted input):** CBOR NaN/Infinity decode no longer
  frees a static-string lexeme (invalid free); JSON-LD context-cache eviction
  no longer uses-after-free; streaming/reader number values now own their bytes
  (no dangling lexeme after the tokenizer/parser buffer is reused); the generic
  `free` no longer double-frees a cloned `Number`'s interior `digits`.
- **Denial-of-service fixes:** recursion depth bounds added across the streaming
  tokenizer, JSONPath, CBOR (including tag nesting), JSON-LD, unmarshal,
  serialize/clone walkers, schema `$ref`, and JSON Patch apply/diff — a
  maliciously deep document now returns an error instead of overflowing the
  stack. Number exponent accumulation saturates instead of panicking;
  `multipleOf` no longer materializes attacker-sized zero padding; the regex
  engine caps bounded repetition and total program size and uses a global step
  budget; the parallel chunker covers the whole input and never reads
  uninitialized results; `Timestamp` conversion validates its range.
- **Output safety:** the emitter escapes U+2028/U+2029 (JS string-literal
  breakout) and validates UTF-8 on the escape path.

### Added
- Inline JSON Schema draft2020-12 conformance floor in `tests/schema_suite.zig`:
  fixture-independent tests that run under `zig build test-schema` with no
  network and no vendored suite, covering `type`, `required`, `properties`,
  `enum`, `const`, `minimum`/`maximum`, `multipleOf`, `items`,
  `anyOf`/`oneOf`/`not`, `$ref`, and ECMA-262 `pattern`/`patternProperties`
  alternation and groups (GAP-0010, GAP-0002 regression coverage).
- `.gitmodules` wiring the official
  [JSON-Schema-Test-Suite](https://github.com/json-schema-org/JSON-Schema-Test-Suite)
  as a submodule at `testdata/JSON-Schema-Test-Suite`. Full file-driven suite
  conformance requires `git submodule update --init`; without it the suite tests
  skip gracefully while the inline floor still runs (GAP-0010).
- `ValidationReport.deinit(allocator)` for explicit, consistent ownership.

### Fixed
- **ECMA-262 regex now supports alternation `|` and grouping `()`** (previously
  silent no-ops that made JSON Schema `pattern`/`patternProperties` reject valid
  strings); rewritten as a Pike NFA (GAP-0002).
- Streaming tokenizer now normalizes fractional numbers correctly (GAP-0001);
  `AsyncIterator` yields values instead of always returning `null` (GAP-0003);
  `diffPatch` compares numbers by value, not lexeme (GAP-0007); JSON Schema
  fails closed on an unresolved `$ref` and propagates `OutOfMemory` from
  combinators instead of deriving a verdict from it.
- Examples build again (`examples/build.zig.zon` added) and were migrated to the
  Zig 0.16 API (GAP-0005); `docs/API.md` reconciled with the implementation
  (GAP-0008); declared minimum Zig version corrected to 0.16.0 (GAP-0012).
- Reconciled the JSON Schema test-suite fixture path in
  `tests/schema_suite.zig` to `testdata/JSON-Schema-Test-Suite/tests/draft2020-12/`,
  matching the declared submodule location so `git submodule update --init`
  lands fixtures where the runner expects them (GAP-0010).
- Restored the `negative_infinity: -Infinity` member to `examples/10_json5.zig`;
  the JSON5 parser now accepts `-Infinity` (GAP-0009), so the example again
  demonstrates the advertised JSON5 Infinity-literal support.

### Performance
- Strict-parser hot path: SIMD whitespace/string scanning, a no-escape string
  fast-path (single `dupe`), and small-object linear key dedup (~44–52% higher
  string/object parse throughput); removed an O(n²) leading-zero strip in number
  normalization.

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
