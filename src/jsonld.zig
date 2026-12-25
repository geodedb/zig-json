// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! JSON-LD (JSON Linked Data) Support
//!
//! Implements JSON-LD 1.1 specification for representing Linked Data in JSON.
//! Provides context expansion, compaction, flattening, and framing operations.
//!
//! Specification: https://www.w3.org/TR/json-ld11/
//!
//! Features:
//! - Context processing and expansion
//! - IRI expansion and compaction
//! - Node object flattening
//! - Framing for data extraction
//! - N-Quads serialization

const std = @import("std");
const string_map = @import("string_map.zig");
const json = @import("json.zig");
const number_mod = @import("number.zig");
const uri_mod = @import("uri");
const value_compare = @import("value_compare.zig");

/// JSON-LD keywords
pub const Keywords = struct {
    pub const context = "@context";
    pub const id = "@id";
    pub const type_kw = "@type";
    pub const value = "@value";
    pub const language = "@language";
    pub const container = "@container";
    pub const list = "@list";
    pub const set = "@set";
    pub const index = "@index";
    pub const reverse = "@reverse";
    pub const graph = "@graph";
    pub const vocab = "@vocab";
    pub const base = "@base";
    pub const version = "@version";
    pub const import_kw = "@import";
    pub const propagate = "@propagate";
    pub const protected = "@protected";
    pub const direction = "@direction";
    pub const json_kw = "@json";
    pub const none = "@none";
    pub const included = "@included";
    pub const nest = "@nest";
    pub const prefix = "@prefix";

    pub fn isKeyword(term: []const u8) bool {
        return term.len > 0 and term[0] == '@';
    }

    pub fn isValidKeyword(term: []const u8) bool {
        if (!isKeyword(term)) return false;
        const keywords = [_][]const u8{
            context, id,      type_kw,   value,     language,  container,
            list,    set,     index,     reverse,   graph,     vocab,
            base,    version, import_kw, propagate, protected, direction,
            json_kw, none,    included,  nest,      prefix,
        };
        for (keywords) |kw| {
            if (std.mem.eql(u8, term, kw)) return true;
        }
        return false;
    }
};

/// IRI types
pub const IriType = enum {
    /// Absolute IRI (e.g., "http://example.org/")
    absolute,
    /// Compact IRI (e.g., "ex:name")
    compact,
    /// Relative IRI reference
    relative,
    /// Blank node identifier (e.g., "_:b0")
    blank,
    /// Keyword (e.g., "@type")
    keyword,
};

/// Determine the type of an IRI
pub fn getIriType(iri: []const u8) IriType {
    if (iri.len == 0) return .relative;

    // Check for keyword
    if (iri[0] == '@') return .keyword;

    // Check for blank node
    if (iri.len >= 2 and iri[0] == '_' and iri[1] == ':') return .blank;

    // Check for absolute IRI (contains "://")
    if (std.mem.indexOf(u8, iri, "://")) |_| return .absolute;

    // Check for compact IRI (contains ":" but not at start)
    if (std.mem.indexOf(u8, iri, ":")) |pos| {
        if (pos > 0 and pos < iri.len - 1) return .compact;
    }

    return .relative;
}

/// Errors that JSON-LD processing can return.
///
/// These supplement the allocator errors (`error.OutOfMemory`) that the
/// recursive algorithms already propagate.
pub const Error = error{
    /// A document, value tree, or context nesting exceeded `Options.max_depth`.
    /// Raised to bound stack usage on untrusted, caller-built `Value` trees
    /// (which are NOT guaranteed to respect the core parser's 256-deep limit).
    MaxDepthExceeded,
    /// A remote `@context` URL was (directly or transitively) re-entered while
    /// it was still being resolved, i.e. a context-resolution cycle.
    RecursiveContext,
    /// A URL-valued `@context` was encountered but no document loader is
    /// configured (or the configured loader returned null for that URL), so the
    /// context cannot be resolved. Raised instead of silently producing output
    /// that ignores the referenced context.
    ContextNotLoaded,
    /// An `@import` context entry was encountered but could not be resolved
    /// (no document loader configured, or the loader returned null). Raised
    /// instead of silently dropping the `@import`.
    ContextImportFailed,
    /// A remote context document is not an object with an `@context` member, or
    /// the one an `@import` refers to has another value in it than an object.
    /// JSON-LD 1.1 calls it "invalid remote context".
    InvalidRemoteContext,
    /// A term has a context of its own (`@context` in its definition), or a
    /// context does not apply to nested nodes (`"@propagate": false`). Neither
    /// is implemented, and ignoring them would give terms another meaning.
    ScopedContextNotSupported,
    /// The IRI of a term depends on the term itself.
    CyclicIriMapping,
    /// `toNQuads` does not support a feature that the document uses, or the
    /// document uses it in a way JSON-LD does not allow.
    NQuadsUnsupported,
    /// `expand`, `compact`, `flatten` or `frame` does not support a feature that
    /// the document, the context or the frame uses, or it is used in a way
    /// JSON-LD does not allow. Also: a context to compact with would change the
    /// meaning of a name in the document. Every operation, `toNQuads` included,
    /// fails with it for a context with a value of the wrong type.
    ExpansionUnsupported,
    /// N-Quads output needs an IRI that contains a character N-Quads does not
    /// allow in one (a control character, a space or any of <>"{}|^`\), or a
    /// type or term is no IRI. Also: the URL of a remote context is relative, and
    /// there is no base to resolve it against.
    InvalidIri,
    /// N-Quads output needs a blank node label that is not one by its grammar.
    InvalidBlankNodeLabel,
    /// Processing one document needed more than `Options.max_operations`.
    ProcessingLimitExceeded,
    /// A context gives a protected term another definition, or removes it.
    ProtectedTermRedefinition,
    /// A null context would remove protected terms.
    InvalidContextNullification,
    /// The value of `@protected` is not a boolean.
    InvalidProtectedValue,
};

/// JSON-LD processing options
pub const Options = struct {
    /// Base IRI for relative IRI resolution
    base: ?[]const u8 = null,
    /// Compact arrays with single elements
    compact_arrays: bool = true,
    /// Compact IRIs using prefixes
    compact_iris: bool = true,
    /// Document loader for remote contexts. It gets an absolute URL: relative
    /// ones are resolved against the document they are in, or `base` for the
    /// document to process. The processor borrows the result:
    /// it must stay valid until the processing call returns, even if the loader
    /// is called again (values from `RemoteContextLoader.loadContext` do).
    document_loader: ?*const fn ([]const u8) ?json.Value = null,
    /// Maximum nesting depth for recursive processing of caller-built `Value`
    /// trees and `@context` chains. Bounds stack usage on untrusted input so a
    /// deeply nested document returns `error.MaxDepthExceeded` instead of
    /// overflowing the stack. The default matches the core parser's nesting cap.
    max_depth: u32 = 256,
    /// Work allowed for one call to `expand`, `compact`, `flatten`, `frame` or
    /// `toNQuads`, including the contexts it loads. Bounds inputs whose cost is
    /// not proportional to their size: every nested `@context` copies all terms
    /// in force, and remote contexts can refer to each other exponentially
    /// often. More work fails with `error.ProcessingLimitExceeded`.
    ///
    /// Roughly, each pass over a value costs 1 to 2, a copied term 2, copied
    /// text 1 per 32 bytes, and loading a remote context 1000. `expand` takes
    /// about 1 for each value of a document and `flatten`, the most expensive
    /// operation, 4 to 12. The default allows a document of several hundred
    /// thousand values, or a few hundred nested contexts on top of a vocabulary
    /// with several thousand terms, and takes a few seconds at most to use up.
    max_operations: u64 = 5_000_000,
    /// Processing mode (1.0 or 1.1)
    processing_mode: ProcessingMode = .@"1.1",
    /// Produce generalized RDF
    produce_generalized_rdf: bool = false,
    /// Frame expansion mode
    frame_expansion: bool = false,
    /// Use native types for values
    use_native_types: bool = false,
    /// Use @container: @set for repeated properties
    use_rdf_type: bool = false,

    pub const ProcessingMode = enum {
        @"1.0",
        @"1.1",
    };
};

// =============================================================================
// Remote Context Loading
// =============================================================================

/// Remote context loader with caching support
/// Provides a framework for loading JSON-LD contexts from URLs
///
/// Ownership: the loader owns every context it holds, each one inside the arena
/// of its own `json.Document`. For a fetched context that is the parsed
/// document itself, for a preloaded one a deep copy. A context is therefore
/// only ever freed as a whole, by dropping its document, and never value by
/// value. Values passed in stay the caller's; values handed out are borrowed.
///
/// A value from `loadContext` stays valid until `releaseEvicted`, `clearCache`
/// or `deinit`, no matter how many contexts are loaded after it: evicting or
/// replacing an entry only takes it out of the cache, and its document is kept
/// until one of those calls. `max_cache_size` therefore does not bound memory
/// on its own; `max_retained_bytes` does. The owner of a long-lived loader
/// should call `releaseEvicted` whenever no value from `loadContext` is in use,
/// such as between documents.
pub const RemoteContextLoader = struct {
    allocator: std.mem.Allocator,
    /// Cache of loaded contexts
    cache: string_map.Map(CacheEntry),
    /// User-provided HTTP fetch function
    fetch_fn: ?*const fn ([]const u8) FetchError![]const u8,
    /// Maximum cache entries
    max_cache_size: usize,
    /// Memory for all contexts, evicted ones included. Loading a context that
    /// does not fit fails: `loadContext` returns null and `preloadContext`
    /// `error.CacheLimitExceeded`. The default has room for a hundred contexts
    /// of some hundred kilobytes, parsed.
    max_retained_bytes: usize = 256 * 1024 * 1024,
    /// Cache hit/miss statistics
    cache_hits: usize,
    cache_misses: usize,
    /// Contexts no longer in the cache that a caller may still be using
    evicted: std.ArrayList(json.Document) = .empty,
    /// Memory of the cached contexts and of the evicted ones
    cached_bytes: usize = 0,
    evicted_bytes: usize = 0,

    const Self = @This();

    pub const FetchError = error{
        NetworkError,
        InvalidUrl,
        NotFound,
        Timeout,
        TooManyRedirects,
    };

    const CacheEntry = struct {
        /// Owns the context, which is `document.root`.
        document: json.Document,
        /// Owned; also the key of the entry.
        url: []const u8,
    };

    /// Well-known JSON-LD context URLs
    pub const WellKnown = struct {
        pub const schema_org = "https://schema.org/";
        pub const activitystreams = "https://www.w3.org/ns/activitystreams";
        pub const security_v1 = "https://w3id.org/security/v1";
        pub const did_v1 = "https://www.w3.org/ns/did/v1";
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .cache = string_map.Map(CacheEntry).init(allocator),
            .fetch_fn = null,
            .max_cache_size = 100,
            .cache_hits = 0,
            .cache_misses = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.freeEntries();
        self.cache.deinit();
        self.evicted.deinit(self.allocator);
    }

    /// Set the HTTP fetch function for loading remote contexts
    pub fn setFetchFunction(self: *Self, fetch: *const fn ([]const u8) FetchError![]const u8) void {
        self.fetch_fn = fetch;
    }

    /// Load a context from a URL (with caching). The result is borrowed; it is
    /// valid until `releaseEvicted`, `clearCache` or `deinit`.
    pub fn loadContext(self: *Self, url: []const u8) ?json.Value {
        // Check cache first
        if (self.cache.get(url)) |entry| {
            self.cache_hits += 1;
            return entry.document.root;
        }

        self.cache_misses += 1;

        // Try to fetch the context
        if (self.fetch_fn) |fetch| {
            const content = fetch(url) catch return null;
            defer self.allocator.free(content);

            // Parse the JSON content
            var parse_err: json.ParseError = undefined;
            var document = json.parse(self.allocator, content, .{}, &parse_err) catch return null;
            return self.store(url, document, self.max_cache_size) catch {
                document.deinit();
                return null;
            };
        }

        return null;
    }

    /// Pre-cache a context for a given URL, replacing any context cached for it.
    /// `context` is copied and stays the caller's to free.
    pub fn preloadContext(self: *Self, url: []const u8, context: json.Value) !void {
        var document = try copyDocument(self.allocator, context);
        errdefer document.deinit();
        _ = try self.store(url, document, null);
    }

    /// Cache `document` for `url`, first evicting an entry if there are already
    /// `capacity` others. Takes ownership of `document` on success only.
    fn store(self: *Self, url: []const u8, document: json.Document, capacity: ?usize) !json.Value {
        const key = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(key);
        try self.cache.ensureUnusedCapacity(1);
        // Room for every entry, so evicting does not fail.
        try self.evicted.ensureUnusedCapacity(self.allocator, self.cache.count());

        const bytes = document.arena.queryCapacity();
        if (bytes > self.max_retained_bytes) return error.CacheLimitExceeded;
        if (self.cache.fetchRemove(url)) |old| self.retire(old.value);
        if (capacity) |max| {
            // Entries are evicted for their memory as well, although it is only
            // available after `releaseEvicted`.
            while (self.cache.count() > 0 and
                (self.cache.count() >= max or self.cached_bytes > self.max_retained_bytes - bytes))
            {
                // Simple eviction: remove the first entry. NEW-005: remove it
                // before freeing it, since the map still reads the key.
                var iter = self.cache.keyIterator();
                const evicted = self.cache.fetchRemove(iter.next().?.*).?;
                self.retire(evicted.value);
            }
        }
        if (self.cached_bytes +| self.evicted_bytes > self.max_retained_bytes - bytes) return error.CacheLimitExceeded;

        self.cached_bytes += bytes;
        self.cache.putAssumeCapacityNoClobber(key, .{ .document = document, .url = key });
        return document.root;
    }

    /// Keep the document of an entry that has left the cache. Needs one unused
    /// slot in `evicted`.
    fn retire(self: *Self, entry: CacheEntry) void {
        self.allocator.free(entry.url);
        self.evicted.appendAssumeCapacity(entry.document);
        const bytes = entry.document.arena.queryCapacity();
        self.cached_bytes -= bytes;
        self.evicted_bytes += bytes;
    }

    /// Free the contexts that are no longer in the cache. No value returned by
    /// an earlier `loadContext` may be in use, unless it is still cached.
    pub fn releaseEvicted(self: *Self) void {
        for (self.evicted.items) |*document| document.deinit();
        self.evicted.clearRetainingCapacity();
        self.evicted_bytes = 0;
    }

    /// Free every context. The map still refers to its entries afterwards.
    fn freeEntries(self: *Self) void {
        self.releaseEvicted();
        var iter = self.cache.valueIterator();
        while (iter.next()) |entry| {
            entry.document.deinit();
            self.allocator.free(entry.url);
        }
    }

    /// Clear the context cache. Ends the validity of every value returned by
    /// `loadContext`.
    pub fn clearCache(self: *Self) void {
        self.freeEntries();
        self.cache.clearRetainingCapacity();
        self.cached_bytes = 0;
        self.cache_hits = 0;
        self.cache_misses = 0;
    }

    /// Get cache statistics
    pub fn getCacheStats(self: *Self) struct { hits: usize, misses: usize, size: usize } {
        return .{
            .hits = self.cache_hits,
            .misses = self.cache_misses,
            .size = self.cache.count(),
        };
    }

    /// Create a document_loader callback function for use with Options.
    ///
    /// LIMITATION (GAP-010): Zig has no stateful closures, so the returned
    /// function pointer cannot capture this loader instance. It therefore
    /// returns the `staticLoader` placeholder, which resolves nothing. Because
    /// `processContext` now treats a null loader result for a URL-valued
    /// `@context` (or `@import`) as `error.ContextNotLoaded` /
    /// `error.ContextImportFailed` rather than silently ignoring it, wiring this
    /// default loader up does NOT produce silently-wrong output — URL contexts
    /// will surface a clear error. To actually resolve remote contexts, supply
    /// your own top-level `fn ([]const u8) ?json.Value` in `Options.document_loader`
    /// that consults a `RemoteContextLoader` (or any cache/preload table) you own.
    pub fn createDocumentLoader(self: *Self) *const fn ([]const u8) ?json.Value {
        _ = self;
        return &staticLoader;
    }
};

// Static loader placeholder - users should create their own callbacks.
//
// Always returns null. A null result for a URL-valued @context is no longer
// silently ignored by the processor: it surfaces as error.ContextNotLoaded
// (or error.ContextImportFailed for @import), so this placeholder can never
// cause silently-wrong expansion/compaction output.
fn staticLoader(url: []const u8) ?json.Value {
    _ = url;
    return null;
}

/// Active context for JSON-LD processing
pub const Context = struct {
    allocator: std.mem.Allocator,
    /// Term definitions
    terms: string_map.Map(TermDefinition),
    /// Base IRI
    base: ?[]const u8,
    /// Vocabulary mapping
    vocab: ?[]const u8,
    /// Default language
    language: ?[]const u8,
    /// Default direction
    direction: ?Direction,
    /// Previous context (for propagation)
    previous: ?*Context,

    pub const Direction = enum { ltr, rtl };

    pub fn init(allocator: std.mem.Allocator) Context {
        return .{
            .allocator = allocator,
            .terms = string_map.Map(TermDefinition).init(allocator),
            .base = null,
            .vocab = null,
            .language = null,
            .direction = null,
            .previous = null,
        };
    }

    pub fn deinit(self: *Context) void {
        var iter = self.terms.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.terms.deinit();
        if (self.base) |b| self.allocator.free(b);
        if (self.vocab) |v| self.allocator.free(v);
        if (self.language) |l| self.allocator.free(l);
    }

    /// Clone the context
    pub fn clone(self: *Context) !*Context {
        const new_ctx = try self.allocator.create(Context);
        errdefer self.allocator.destroy(new_ctx);
        new_ctx.* = Context.init(self.allocator);
        errdefer new_ctx.deinit();
        new_ctx.base = if (self.base) |b| try self.allocator.dupe(u8, b) else null;
        new_ctx.vocab = if (self.vocab) |v| try self.allocator.dupe(u8, v) else null;
        new_ctx.language = if (self.language) |l| try self.allocator.dupe(u8, l) else null;
        new_ctx.direction = self.direction;

        var iter = self.terms.iterator();
        while (iter.next()) |entry| {
            var term_def = try entry.value_ptr.clone(self.allocator);
            errdefer term_def.deinit(self.allocator);
            const key = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(key);
            try new_ctx.terms.put(key, term_def);
        }

        return new_ctx;
    }

    /// Bytes of text that `clone` copies.
    fn textLen(self: *const Context) usize {
        var total = optionalLen(self.base) + optionalLen(self.vocab) + optionalLen(self.language);
        var iter = self.terms.iterator();
        while (iter.next()) |entry| {
            const def = entry.value_ptr;
            total += entry.key_ptr.len + optionalLen(def.iri) + optionalLen(def.type_mapping) +
                optionalLen(def.language) + optionalLen(def.nest) + optionalLen(def.index);
        }
        return total;
    }

    /// Get term definition
    pub fn getTerm(self: *const Context, term: []const u8) ?TermDefinition {
        return self.terms.get(term);
    }

    /// Expand an IRI, compact IRI or keyword as the IRI expansion algorithm of
    /// JSON-LD 1.1 does: `vocab` allows terms and the vocabulary mapping, as for
    /// keys and types, `document_relative` the base IRI, as for identifiers.
    /// Returns newly allocated memory that the caller must free, or null if
    /// `value` stands for no IRI.
    pub fn expandIri(self: *const Context, value: []const u8, vocab: bool, document_relative: bool) !?[]const u8 {
        const a = self.allocator;
        if (Keywords.isKeyword(value)) return if (Keywords.isValidKeyword(value)) try a.dupe(u8, value) else null;

        if (self.terms.get(value)) |term_def| {
            if (term_def.iri) |iri| {
                if (vocab or Keywords.isKeyword(iri)) return try a.dupe(u8, iri);
            } else if (vocab) return null;
        }

        if (std.mem.startsWith(u8, value, "_:")) return try a.dupe(u8, value);
        if (splitCompactIri(value)) |parts| {
            if (self.terms.get(parts.prefix)) |prefix_def| {
                if (prefix_def.prefix and prefix_def.iri != null) {
                    return try std.mem.concat(a, u8, &.{ prefix_def.iri.?, parts.suffix });
                }
            }
        }
        if (hasScheme(value)) return try a.dupe(u8, value);

        if (vocab) if (self.vocab) |v| return try std.mem.concat(a, u8, &.{ v, value });
        return if (document_relative) resolveIri(a, self.base, value) else null;
    }
};

fn optionalLen(text: ?[]const u8) usize {
    return if (text) |t| t.len else 0;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// Term definition in active context
pub const TermDefinition = struct {
    /// The IRI this term expands to
    iri: ?[]const u8,
    /// Whether this term is a prefix
    prefix: bool,
    /// Type coercion
    type_mapping: ?[]const u8,
    /// Language tagging
    language: ?[]const u8,
    /// Direction
    direction: ?Context.Direction,
    /// No direction, whatever the default is
    no_direction: bool = false,
    /// Container type
    container: ContainerType,
    /// Nest term
    nest: ?[]const u8,
    /// Index mapping
    index: ?[]const u8,
    /// Context for this term
    local_context: ?json.Value,
    /// Whether definition is protected
    protected: bool,
    /// Reverse property
    reverse: bool,
    /// The definition has something that is not in the other fields.
    unsupported: bool = false,

    pub const ContainerType = enum {
        none,
        list,
        set,
        index,
        language,
        id,
        graph,
        type_kw,
    };

    pub fn init() TermDefinition {
        return .{
            .iri = null,
            .prefix = false,
            .type_mapping = null,
            .language = null,
            .direction = null,
            .container = .none,
            .nest = null,
            .index = null,
            .local_context = null,
            .protected = false,
            .reverse = false,
        };
    }

    pub fn deinit(self: *TermDefinition, allocator: std.mem.Allocator) void {
        if (self.iri) |i| allocator.free(i);
        if (self.type_mapping) |t| allocator.free(t);
        if (self.language) |l| allocator.free(l);
        if (self.nest) |n| allocator.free(n);
        if (self.index) |i| allocator.free(i);
    }

    /// Whether the term at most gives its values a type or a language.
    fn keepsValues(self: *const TermDefinition) bool {
        if (self.reverse or self.unsupported) return false;
        if (self.container != .none and self.container != .set) return false;
        const mapping = self.type_mapping orelse return true;
        return !Keywords.isKeyword(mapping) or self.isReference() or std.mem.eql(u8, mapping, Keywords.none);
    }

    /// Whether strings are IRIs.
    fn isReference(self: *const TermDefinition) bool {
        const mapping = self.type_mapping orelse return false;
        return std.mem.eql(u8, mapping, Keywords.id) or std.mem.eql(u8, mapping, Keywords.vocab);
    }

    /// The type that the term gives to literals.
    fn datatype(self: *const TermDefinition) ?[]const u8 {
        const mapping = self.type_mapping orelse return null;
        return if (self.isReference() or std.mem.eql(u8, mapping, Keywords.none)) null else mapping;
    }

    /// Whether both definitions are the same apart from `protected`.
    fn sameExceptProtected(self: *const TermDefinition, other: *const TermDefinition) bool {
        return optionalEql(self.iri, other.iri) and
            self.prefix == other.prefix and
            optionalEql(self.type_mapping, other.type_mapping) and
            optionalEql(self.language, other.language) and
            self.direction == other.direction and
            self.no_direction == other.no_direction and
            self.container == other.container and
            optionalEql(self.nest, other.nest) and
            optionalEql(self.index, other.index) and
            self.local_context == null and other.local_context == null and
            self.reverse == other.reverse and
            self.unsupported == other.unsupported;
    }

    pub fn clone(self: *const TermDefinition, allocator: std.mem.Allocator) !TermDefinition {
        var copy = self.*;
        copy.iri = null;
        copy.type_mapping = null;
        copy.language = null;
        copy.nest = null;
        copy.index = null;
        errdefer copy.deinit(allocator);
        if (self.iri) |i| copy.iri = try allocator.dupe(u8, i);
        if (self.type_mapping) |t| copy.type_mapping = try allocator.dupe(u8, t);
        if (self.language) |l| copy.language = try allocator.dupe(u8, l);
        if (self.nest) |n| copy.nest = try allocator.dupe(u8, n);
        if (self.index) |i| copy.index = try allocator.dupe(u8, i);
        return copy;
    }
};

/// A node of the node map, an owned object. Once the same node occurs again,
/// its members and their values are indexed, so that merging does not search
/// them for each new one.
const MergedNode = struct {
    /// The node; `.null` while `members` has its content.
    value: json.Value,
    members: std.ArrayList(Member) = .empty,
    /// Position of each key in `members`
    keys: string_map.MapUnmanaged(u32) = .empty,
    /// The last of the `seen` values with each `valueHash`
    hashes: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    seen: std.ArrayList(Seen) = .empty,

    const Member = struct {
        /// Owned
        key: []const u8,
        /// `.null` while `items` has its content
        value: json.Value,
        /// The values, once there is one to add
        items: ?std.ArrayList(json.Value) = null,
    };

    /// A value of the member at `member`. Borrowed from it.
    const Seen = struct { member: u32, value: json.Value, previous: ?u32 };

    const MergeError = Error || std.mem.Allocator.Error;

    fn deinit(self: *MergedNode, a: std.mem.Allocator) void {
        freeValue(a, self.value);
        for (self.members.items) |*m| {
            a.free(m.key);
            freeValue(a, m.value);
            if (m.items) |*items| {
                for (items.items) |item| freeValue(a, item);
                items.deinit(a);
            }
        }
        self.members.deinit(a);
        self.keys.deinit(a);
        self.hashes.deinit(a);
        self.seen.deinit(a);
        self.* = .{ .value = .null };
    }

    /// Move the node out.
    fn take(self: *MergedNode, a: std.mem.Allocator) std.mem.Allocator.Error!json.Value {
        if (self.value == .obj) {
            defer self.value = .null;
            return self.value;
        }
        const obj = try a.alloc(json.Member, self.members.items.len);
        errdefer a.free(obj);
        for (self.members.items) |*m| {
            if (m.items) |*items| {
                // Not in one step, which would leave half a value on failure.
                const arr = try items.toOwnedSlice(a);
                m.value = .{ .arr = arr };
                m.items = null;
            }
        }
        for (obj, self.members.items) |*member, m| member.* = .{ .k = m.key, .v = m.value };
        self.members.clearRetainingCapacity();
        return .{ .obj = obj };
    }

    /// Add the properties of `members`. A property that both have gets the
    /// values of both, without duplicates.
    fn merge(self: *MergedNode, p: *Processor, members: []const json.Member, depth: u32) MergeError!void {
        if (self.value == .obj) try self.index(p);
        for (members) |member| {
            if (std.mem.eql(u8, member.k, Keywords.id)) continue;
            try p.spend(1, member.k.len);
            if (self.keys.get(member.k)) |i| {
                try self.addValues(p, i, member.v, depth);
                continue;
            }
            try self.members.ensureUnusedCapacity(p.allocator, 1);
            try self.keys.ensureUnusedCapacity(p.allocator, 1);
            const key = try p.allocator.dupe(u8, member.k);
            errdefer p.allocator.free(key);
            const value = try cloneValueDepth(p.allocator, member.v, depth, p.options.max_depth);
            self.keys.putAssumeCapacity(key, @intCast(self.members.items.len));
            self.members.appendAssumeCapacity(.{ .key = key, .value = value });
        }
    }

    /// Move the content of `value` to `members`.
    fn index(self: *MergedNode, p: *Processor) MergeError!void {
        const obj = self.value.obj;
        for (obj) |m| try p.spend(1, m.k.len);
        try self.members.ensureUnusedCapacity(p.allocator, obj.len);
        try self.keys.ensureUnusedCapacity(p.allocator, @intCast(obj.len));
        for (obj, 0..) |m, i| {
            // The first of several members with the same key is the one to add to.
            const slot = self.keys.getOrPutAssumeCapacity(m.k);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
            self.members.appendAssumeCapacity(.{ .key = m.k, .value = m.v });
        }
        self.value = .null;
        p.allocator.free(obj);
    }

    /// Add `value`, or each of its items, to the member at `i` unless it is
    /// already there.
    fn addValues(self: *MergedNode, p: *Processor, i: u32, value: json.Value, depth: u32) MergeError!void {
        if (depth > p.options.max_depth) return Error.MaxDepthExceeded;
        if (value == .arr) {
            for (value.arr) |item| try self.addValues(p, i, item, depth + 1);
            return;
        }
        const a = p.allocator;
        const member = &self.members.items[i];
        if (member.items == null) {
            const is_array = member.value == .arr;
            if (!is_array and try value_compare.eql(p, member.value, value)) return;
            const old: []const json.Value = if (is_array) member.value.arr else &.{member.value};
            // What is in the index already if this fails is never looked for.
            for (old) |item| try self.remember(p, i, item, try valueHash(p, i, item));
            if (is_array) {
                member.items = .fromOwnedSlice(member.value.arr);
            } else {
                var items: std.ArrayList(json.Value) = .empty;
                try items.append(a, member.value);
                member.items = items;
            }
            member.value = .null;
        }

        const hash = try valueHash(p, i, value);
        var candidate = self.hashes.get(hash);
        while (candidate) |c| {
            const seen = self.seen.items[c];
            try p.spend(1, 0);
            if (seen.member == i and try value_compare.eql(p, seen.value, value)) return;
            candidate = seen.previous;
        }

        const items = &member.items.?;
        try items.ensureUnusedCapacity(a, 1);
        const copy = try cloneValueDepth(a, value, depth, p.options.max_depth);
        errdefer freeValue(a, copy);
        try self.remember(p, i, copy, hash);
        items.appendAssumeCapacity(copy);
    }

    /// A hash of `value` as a value of the member at `i`. Many members can have
    /// the same value.
    fn valueHash(p: *Processor, i: u32, value: json.Value) MergeError!u64 {
        return try value_compare.hash(p, value) +% (@as(u64, i) + 1) *% 0x9E3779B97F4A7C15;
    }

    fn remember(self: *MergedNode, p: *Processor, i: u32, value: json.Value, hash: u64) MergeError!void {
        try self.seen.ensureUnusedCapacity(p.allocator, 1);
        const slot = try self.hashes.getOrPut(p.allocator, hash);
        self.seen.appendAssumeCapacity(.{
            .member = i,
            .value = value,
            .previous = if (slot.found_existing) slot.value_ptr.* else null,
        });
        slot.value_ptr.* = @intCast(self.seen.items.len - 1);
    }
};

/// A context by its IRIs, for compacting. Borrows from the context.
const InverseContext = struct {
    context: *const Context,
    /// The best term with each IRI, see `isBetter`
    terms: string_map.MapUnmanaged([]const u8) = .empty,
    /// The terms that are prefixes. Those that make an IRI shortest come first.
    prefixes: std.ArrayList(Prefix) = .empty,

    const Prefix = struct {
        term: []const u8,
        iri: []const u8,

        fn lessThan(_: void, a: Prefix, b: Prefix) bool {
            const a_len = a.term.len + b.iri.len;
            const b_len = b.term.len + a.iri.len;
            return if (a_len != b_len) a_len < b_len else isBetter(a.term, b.term);
        }
    };

    /// Whether to use `term` rather than `other`: the shorter one, or else the
    /// lexicographically least.
    fn isBetter(term: []const u8, other: []const u8) bool {
        return if (term.len != other.len) term.len < other.len else std.mem.lessThan(u8, term, other);
    }

    fn init(a: std.mem.Allocator, context: *const Context) std.mem.Allocator.Error!InverseContext {
        var self: InverseContext = .{ .context = context };
        errdefer self.deinit(a);
        try self.terms.ensureTotalCapacity(a, context.terms.count());
        var iter = context.terms.iterator();
        while (iter.next()) |entry| {
            const term = entry.key_ptr.*;
            const iri = entry.value_ptr.iri orelse continue;
            if (entry.value_ptr.prefix) try self.prefixes.append(a, .{ .term = term, .iri = iri });
            // A value of such a term would not keep its meaning.
            if (!entry.value_ptr.keepsValues()) continue;
            const slot = self.terms.getOrPutAssumeCapacity(iri);
            if (!slot.found_existing or isBetter(term, slot.value_ptr.*)) slot.value_ptr.* = term;
        }
        std.mem.sort(Prefix, self.prefixes.items, {}, Prefix.lessThan);
        return self;
    }

    fn deinit(self: *InverseContext, a: std.mem.Allocator) void {
        self.terms.deinit(a);
        self.prefixes.deinit(a);
    }
};

/// JSON-LD Processor
pub const Processor = struct {
    allocator: std.mem.Allocator,
    options: Options,
    active_context: Context,
    /// Per-instance blank node counter. Used to mint deterministic blank node
    /// identifiers (`_:bN`) during flattening. Being per-instance (rather than a
    /// module-global `var`) makes blank node numbering deterministic per run and
    /// free of cross-instance data races / collisions.
    blank_node_counter: u64,
    /// Set of remote `@context` URLs currently being resolved. Used by
    /// `processContext` to detect resolution cycles (a loader returning a
    /// self-referential or mutually-referential context) and fail with
    /// `error.RecursiveContext` instead of looping forever.
    resolving_contexts: string_map.Map(void),
    /// Blank node labels of the document being processed, borrowed from it.
    /// `generateBlankNodeId` does not mint any of these. Empty between calls.
    reserved_labels: string_map.Map(void),
    /// What is left of `Options.max_operations` for the current call.
    operations_left: u64,

    const Self = @This();

    /// Cost of asking the document loader for a context.
    const remote_context_cost = 1000;

    pub fn init(allocator: std.mem.Allocator, options: Options) Self {
        return .{
            .allocator = allocator,
            .options = options,
            .active_context = Context.init(allocator),
            .blank_node_counter = 0,
            .resolving_contexts = string_map.Map(void).init(allocator),
            .reserved_labels = string_map.Map(void).init(allocator),
            .operations_left = options.max_operations,
        };
    }

    pub fn deinit(self: *Self) void {
        self.active_context.deinit();
        self.resolving_contexts.deinit();
        self.reserved_labels.deinit();
    }

    /// Start the budget for one public call.
    fn resetBudget(self: *Self) void {
        self.operations_left = self.options.max_operations;
    }

    /// Charge `operations`, and `text_len` bytes of copied text, to the budget.
    fn spend(self: *Self, operations: usize, text_len: usize) Error!void {
        const cost = @as(u64, operations) + text_len / 32;
        if (cost > self.operations_left) {
            self.operations_left = 0;
            return Error.ProcessingLimitExceeded;
        }
        self.operations_left -= cost;
    }

    /// For `value_compare`
    pub fn step(self: *Self, n: u64) Error!void {
        try self.spend(@intCast(n), 0);
    }

    /// Charge what copying `value` costs.
    fn spendCopy(self: *Self, value: json.Value) Error!void {
        switch (value) {
            .null, .bool, .num => try self.spend(1, 0),
            .str => |s| try self.spend(1, s.len),
            .arr => |arr| {
                try self.spend(1, 0);
                for (arr) |item| try self.spendCopy(item);
            },
            .obj => |obj| {
                try self.spend(1, 0);
                for (obj) |member| {
                    try self.spend(0, member.k.len);
                    try self.spendCopy(member.v);
                }
            },
        }
    }

    // =========================================================================
    // Expansion Algorithm (Section 5.1)
    // =========================================================================

    /// Expand a JSON-LD document: names become IRIs and `@context` is gone.
    ///
    /// The result means the same as the document, but does not have the regular
    /// form that JSON-LD prescribes: a single value stays outside of an array,
    /// and a value without a type or a language stays outside of a value object.
    /// Terms with a type or a language give value objects and references, those
    /// with the container `@list` lists. A member whose name is neither a term
    /// nor an IRI has no meaning in JSON-LD and is dropped.
    ///
    /// Fails with `Error.ExpansionUnsupported` for what it does not support:
    /// `@nest`, reverse terms, and containers other than `@list` and `@set`.
    pub fn expand(self: *Self, document: json.Value) !json.Value {
        self.resetBudget();
        return self.expandDocument(document);
    }

    /// `expand` within the budget of the current call.
    fn expandDocument(self: *Self, document: json.Value) !json.Value {
        return self.expandInternal(document, &self.active_context, .{}, 0);
    }

    const ExpandError = Error || std.mem.Allocator.Error;

    /// What a value belongs to.
    const Place = struct {
        /// Whether it is a value of a property
        property: bool = false,
        /// The definition of the term it is a value of
        def: ?TermDefinition = null,
        /// Whether it is an item of a list
        list: bool = false,
    };

    /// The name of a member.
    const Key = struct {
        /// An IRI, a blank node label or a keyword. Owned
        name: []const u8,
        def: ?TermDefinition = null,
    };

    fn expandInternal(self: *Self, element: json.Value, active_context: *Context, place: Place, depth: u32) ExpandError!json.Value {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;
        try self.spend(1, 0);

        switch (element) {
            .null => return .null,
            .bool, .num, .str => return self.expandScalar(element, active_context, place),
            .arr => |arr| {
                // Expand each element in the array
                var result: std.ArrayList(json.Value) = .empty;
                // Contents-freeing errdefer (NASR-002): on the error unwind
                // (e.g. MaxDepthExceeded) free each already-expanded child
                // subtree before deiniting the spine, not just the buffer.
                errdefer {
                    for (result.items) |item| freeValue(self.allocator, item);
                    result.deinit(self.allocator);
                }

                for (arr) |item| {
                    var expanded = try self.expandInternal(item, active_context, place, depth + 1);
                    errdefer freeValue(self.allocator, expanded);
                    if (place.list and expanded == .arr) {
                        // A list in a list, but only for a term that says so
                        if (item != .arr or place.def == null or place.def.?.container != .list) return Error.ExpansionUnsupported;
                        expanded = try self.wrapList(expanded);
                    }
                    if (expanded != .null) {
                        try result.append(self.allocator, expanded);
                    }
                }

                return .{ .arr = try result.toOwnedSlice(self.allocator) };
            },
            .obj => |obj| {
                // Check for @context and process it
                var local_context = active_context;
                defer if (local_context != active_context) {
                    local_context.deinit();
                    self.allocator.destroy(local_context);
                };
                if (memberValue(obj, Keywords.context)) |context| {
                    local_context = try self.processContext(active_context, context, depth + 1);
                }

                const keys = try self.allocator.alloc(?Key, obj.len);
                @memset(keys, null);
                defer {
                    for (keys) |key| if (key) |k| self.allocator.free(k.name);
                    self.allocator.free(keys);
                }
                for (keys, obj) |*key, member| {
                    if (!std.mem.eql(u8, member.k, Keywords.context)) key.* = try self.expandKey(local_context, member.k);
                }

                if (try findKey(obj, keys, Keywords.value)) |value| {
                    return self.expandValueObject(value, obj, keys, local_context, depth);
                }
                if (try findKey(obj, keys, Keywords.list)) |items| {
                    try allowOnly(keys, &.{Keywords.list});
                    if (items == .null) return Error.ExpansionUnsupported;
                    const inner: Place = .{ .property = true, .def = place.def, .list = true };
                    const expanded = try self.expandInternal(items, local_context, inner, depth + 1);
                    errdefer freeValue(self.allocator, expanded);
                    return self.wrapList(expanded);
                }
                if (try findKey(obj, keys, Keywords.set)) |items| {
                    try allowOnly(keys, &.{ Keywords.set, Keywords.index });
                    return self.expandInternal(items, local_context, .{ .property = place.property, .def = place.def }, depth + 1);
                }
                return self.expandNode(obj, keys, local_context, depth);
            },
        }
    }

    /// Expand the members of a node object. Takes the names out of `keys`.
    fn expandNode(self: *Self, obj: []const json.Member, keys: []?Key, context: *Context, depth: u32) ExpandError!json.Value {
        const a = self.allocator;
        var result: std.ArrayList(json.Member) = .empty;
        // Contents-freeing errdefer (NASR-002): on the error unwind free each
        // already-appended member's key string and expanded value subtree
        // before deiniting the spine.
        errdefer {
            for (result.items) |m| {
                a.free(m.k);
                freeValue(a, m.v);
            }
            result.deinit(a);
        }
        // Several names can stand for the same IRI.
        var positions: string_map.MapUnmanaged(usize) = .empty;
        defer positions.deinit(a);

        for (obj, keys) |member, *slot| {
            const key = slot.* orelse continue;
            const value = if (Keywords.isKeyword(key.name))
                try self.expandKeyword(key.name, member.v, context, depth)
            else
                try self.expandProperty(key.def, member.v, context, depth);
            if (value == .null) continue;
            errdefer freeValue(a, value);

            if (positions.get(key.name)) |i| {
                if (Keywords.isKeyword(key.name) and !std.mem.eql(u8, key.name, Keywords.type_kw)) return Error.ExpansionUnsupported;
                result.items[i].v = try self.joinValues(result.items[i].v, value);
                continue;
            }
            try result.ensureUnusedCapacity(a, 1);
            try positions.put(a, key.name, result.items.len);
            result.appendAssumeCapacity(.{ .k = key.name, .v = value });
            slot.* = null;
        }

        return .{ .obj = try result.toOwnedSlice(a) };
    }

    /// An array of the values of both. Takes them over on success.
    fn joinValues(self: *Self, first: json.Value, second: json.Value) ExpandError!json.Value {
        const parts = [_][]const json.Value{
            if (first == .arr) first.arr else &.{first},
            if (second == .arr) second.arr else &.{second},
        };
        try self.spend(1 + (parts[0].len + parts[1].len) / 4, 0);
        const all = try std.mem.concat(self.allocator, json.Value, &parts);
        if (first == .arr) self.allocator.free(first.arr);
        if (second == .arr) self.allocator.free(second.arr);
        return .{ .arr = all };
    }

    fn expandKeyword(self: *Self, name: []const u8, value: json.Value, context: *Context, depth: u32) ExpandError!json.Value {
        if (std.mem.eql(u8, name, Keywords.id)) {
            // Frames can have several.
            if (value != .str and !self.options.frame_expansion) return Error.ExpansionUnsupported;
            return self.expandIris(value, context, false);
        }
        if (std.mem.eql(u8, name, Keywords.type_kw)) return self.expandIris(value, context, true);
        if (std.mem.eql(u8, name, Keywords.graph) or std.mem.eql(u8, name, Keywords.included)) {
            return self.expandInternal(value, context, .{}, depth + 1);
        }
        if (std.mem.eql(u8, name, Keywords.index) and value == .str) {
            try self.spend(0, value.str.len);
            return .{ .str = try self.allocator.dupe(u8, value.str) };
        }
        if (std.mem.eql(u8, name, Keywords.reverse) and value == .obj) {
            const expanded = try self.expandInternal(value, context, .{}, depth + 1);
            errdefer freeValue(self.allocator, expanded);
            if (expanded != .obj) return Error.ExpansionUnsupported;
            for (expanded.obj) |member| if (Keywords.isKeyword(member.k)) return Error.ExpansionUnsupported;
            return expanded;
        }
        return Error.ExpansionUnsupported;
    }

    fn expandProperty(self: *Self, def: ?TermDefinition, value: json.Value, context: *Context, depth: u32) ExpandError!json.Value {
        var place: Place = .{ .property = true, .def = def };
        if (def) |d| {
            if (d.type_mapping != null and std.mem.eql(u8, d.type_mapping.?, Keywords.json_kw)) {
                if (d.reverse or d.unsupported or d.container != .none) return Error.ExpansionUnsupported;
                return self.newObject(&.{
                    .{ .k = Keywords.value, .v = value },
                    .{ .k = Keywords.type_kw, .v = .{ .str = Keywords.json_kw } },
                }, depth);
            }
            place.list = d.container == .list;
            var plain = d;
            if (place.list) plain.container = .none;
            if (!plain.keepsValues()) return Error.ExpansionUnsupported;
        }
        const expanded = try self.expandInternal(value, context, place, depth + 1);
        errdefer freeValue(self.allocator, expanded);
        if (!place.list or expanded == .null) return expanded;
        if (expanded == .obj and memberValue(expanded.obj, Keywords.list) != null) return expanded;
        return self.wrapList(expanded);
    }

    /// Give a literal the type or the language of its term.
    fn expandScalar(self: *Self, value: json.Value, context: *const Context, place: Place) ExpandError!json.Value {
        if (place.property) {
            if (place.def) |def| {
                if (def.isReference() and value == .str) {
                    const vocab = std.mem.eql(u8, def.type_mapping.?, Keywords.vocab);
                    const iri = try self.expandIriText(value.str, context, vocab);
                    defer self.allocator.free(iri);
                    return self.newObject(&.{.{ .k = Keywords.id, .v = .{ .str = iri } }}, 0);
                }
                if (def.datatype()) |iri| {
                    if (!isIriOrBlank(iri)) return Error.InvalidIri;
                    return self.newObject(&.{
                        .{ .k = Keywords.value, .v = value },
                        .{ .k = Keywords.type_kw, .v = .{ .str = iri } },
                    }, 0);
                }
            }
            if (value == .str) {
                const text = textDefaults(place.def, context);
                var members: [3]json.Member = undefined;
                members[0] = .{ .k = Keywords.value, .v = value };
                var len: usize = 1;
                if (text.language) |tag| {
                    members[len] = .{ .k = Keywords.language, .v = .{ .str = tag } };
                    len += 1;
                }
                if (text.direction) |direction| {
                    members[len] = .{ .k = Keywords.direction, .v = .{ .str = @tagName(direction) } };
                    len += 1;
                }
                if (len > 1) return self.newObject(members[0..len], 0);
            }
        }
        if (value == .str) try self.spend(0, value.str.len);
        return cloneValueDepth(self.allocator, value, 0, self.options.max_depth);
    }

    /// The language and the direction that a string of the term `def` has.
    fn textDefaults(def: ?TermDefinition, context: *const Context) struct { language: ?[]const u8, direction: ?Context.Direction } {
        const own: TermDefinition = def orelse .init();
        const language = own.language orelse context.language orelse "";
        return .{
            .language = if (language.len > 0) language else null,
            .direction = own.direction orelse if (own.no_direction) null else context.direction,
        };
    }

    fn expandValueObject(self: *Self, value: json.Value, obj: []const json.Member, keys: []const ?Key, context: *const Context, depth: u32) ExpandError!json.Value {
        try allowOnly(keys, &.{ Keywords.value, Keywords.type_kw, Keywords.language, Keywords.direction, Keywords.index });
        // Patterns in a frame can have arrays and empty objects in every place.
        const framing = self.options.frame_expansion;
        const datatype = try findKey(obj, keys, Keywords.type_kw);
        const language = try findKey(obj, keys, Keywords.language);
        const direction = try findKey(obj, keys, Keywords.direction);
        const index = try findKey(obj, keys, Keywords.index);
        const is_json = datatype != null and datatype.? == .str and std.mem.eql(u8, datatype.?.str, Keywords.json_kw);
        if (!framing) {
            if (value == .null and !is_json) return .null;
            if ((value == .obj or value == .arr) and !is_json) return Error.ExpansionUnsupported;
            for ([_]?json.Value{ datatype, language, direction, index }) |text| {
                if (text != null and text.? != .str) return Error.ExpansionUnsupported;
            }
            if (language != null or direction != null) {
                if (datatype != null or value != .str) return Error.ExpansionUnsupported;
            }
            if (direction) |d| if (std.meta.stringToEnum(Context.Direction, d.str) == null) return Error.ExpansionUnsupported;
        }

        var members: [5]json.Member = undefined;
        members[0] = .{ .k = Keywords.value, .v = value };
        var len: usize = 1;
        const iris: ?json.Value = if (datatype == null or is_json) null else try self.expandIris(datatype.?, context, true);
        defer if (iris) |v| freeValue(self.allocator, v);
        if (iris != null and iris.? == .str and !isIriOrBlank(iris.?.str)) return Error.InvalidIri;
        for (
            [_][]const u8{ Keywords.type_kw, Keywords.language, Keywords.direction, Keywords.index },
            [_]?json.Value{ iris orelse datatype, language, direction, index },
        ) |name, member| {
            members[len] = .{ .k = name, .v = member orelse continue };
            len += 1;
        }
        return self.newObject(members[0..len], depth);
    }

    /// Expand an IRI or an array of them.
    fn expandIris(self: *Self, value: json.Value, context: *const Context, vocab: bool) ExpandError!json.Value {
        switch (value) {
            .str => |name| return .{ .str = try self.expandIriText(name, context, vocab) },
            .arr => |names| {
                const iris = try self.allocator.alloc(json.Value, names.len);
                var filled: usize = 0;
                errdefer {
                    for (iris[0..filled]) |iri| freeValue(self.allocator, iri);
                    self.allocator.free(iris);
                }
                for (iris, names) |*iri, name| {
                    if (name != .str) return Error.ExpansionUnsupported;
                    iri.* = .{ .str = try self.expandIriText(name.str, context, vocab) };
                    filled += 1;
                }
                return .{ .arr = iris };
            },
            // In a frame, this matches anything.
            .obj => |obj| if (self.options.frame_expansion and obj.len == 0) return self.newObject(&.{}, 0),
            else => {},
        }
        return Error.ExpansionUnsupported;
    }

    /// Expand an identifier or, with `vocab`, a type. A relative one stays as it
    /// is if there is no base. Owned by the caller.
    fn expandIriText(self: *Self, name: []const u8, context: *const Context, vocab: bool) ExpandError![]const u8 {
        try self.spend(1, name.len);
        if (Keywords.isKeyword(name)) return Error.ExpansionUnsupported;
        if (vocab) if (context.terms.get(name)) |def| if (def.iri == null) return Error.InvalidIri;
        const base = context.base orelse self.options.base;
        const iri = try context.expandIri(name, vocab, false) orelse
            try resolveIri(self.allocator, base, name) orelse
            try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(iri);
        try self.spend(0, iri.len);
        if (Keywords.isKeyword(iri)) return Error.ExpansionUnsupported;
        return iri;
    }

    /// What `name` stands for as the name of a member. Null if the member is to
    /// be ignored: its term has no IRI, or it is neither a term nor an IRI.
    fn expandKey(self: *Self, context: *const Context, name: []const u8) ExpandError!?Key {
        try self.spend(0, name.len);
        const def = context.getTerm(name);
        if (def != null and def.?.iri == null) return null;
        const expanded = try context.expandIri(name, true, false) orelse blk: {
            if (Keywords.isKeyword(name)) return Error.ExpansionUnsupported;
            break :blk try self.allocator.dupe(u8, name);
        };
        errdefer self.allocator.free(expanded);
        try self.spend(0, expanded.len);
        if (Keywords.isKeyword(expanded)) {
            if (!Keywords.isValidKeyword(expanded)) return Error.ExpansionUnsupported;
        } else if (std.mem.indexOfScalar(u8, expanded, ':') == null) {
            // The IRI of a reverse term is not that of its `@id`.
            if (def) |d| if (d.reverse or d.unsupported) return Error.ExpansionUnsupported;
            self.allocator.free(expanded);
            return null;
        }
        return .{ .name = expanded, .def = def };
    }

    /// The value of the keyword `name`. Two of them are an error.
    fn findKey(obj: []const json.Member, keys: []const ?Key, name: []const u8) Error!?json.Value {
        var found: ?json.Value = null;
        for (obj, keys) |member, key| {
            if (key == null or !std.mem.eql(u8, key.?.name, name)) continue;
            if (found != null) return Error.ExpansionUnsupported;
            found = member.v;
        }
        return found;
    }

    fn allowOnly(keys: []const ?Key, names: []const []const u8) Error!void {
        for (keys) |key| {
            const k = key orelse continue;
            for (names) |name| {
                if (std.mem.eql(u8, k.name, name)) break;
            } else return Error.ExpansionUnsupported;
        }
    }

    /// An object with copies of `members`.
    fn newObject(self: *Self, members: []const json.Member, depth: u32) ExpandError!json.Value {
        const object = try cloneValueDepth(self.allocator, .{ .obj = @constCast(members) }, depth, self.options.max_depth);
        errdefer freeValue(self.allocator, object);
        // Not before: the copy is what limits the depth.
        try self.spendCopy(object);
        return object;
    }

    /// `{"@list": items}`. Takes over `items` on success.
    fn wrapList(self: *Self, items: json.Value) std.mem.Allocator.Error!json.Value {
        const members = try self.allocator.alloc(json.Member, 1);
        errdefer self.allocator.free(members);
        members[0] = .{ .k = try self.allocator.dupe(u8, Keywords.list), .v = items };
        return .{ .obj = members };
    }

    // =========================================================================
    // Context Processing (Section 5.2)
    // =========================================================================

    fn processContext(self: *Self, active_context: *Context, local_context: json.Value, depth: u32) (Error || std.mem.Allocator.Error)!*Context {
        return self.processContextPart(active_context, local_context, .{}, depth);
    }

    /// Where a context comes from.
    const ContextPart = struct {
        /// The `@protected` of the context that imports this one, if it has
        /// any; it takes precedence, as if both were one.
        importing_protected: ?bool = null,
        /// Whether it was loaded by its URL. The `@base` in such a context
        /// does not apply to the document that refers to it.
        remote: bool = false,
        /// The URL of the document it is in, if that is not the one to process.
        url: ?[]const u8 = null,
    };

    /// The absolute URL that a context in `part` names. Owned by the caller.
    fn contextUrl(self: *Self, url: []const u8, part: ContextPart) (Error || std.mem.Allocator.Error)![]const u8 {
        const base = part.url orelse self.options.base;
        try self.spend(1, url.len +| if (base) |b| b.len else 0);
        return try resolveIri(self.allocator, base, url) orelse Error.InvalidIri;
    }

    /// The context in a remote context document: the value of `@context`.
    fn remoteContext(document: json.Value) Error!json.Value {
        if (document != .obj) return Error.InvalidRemoteContext;
        for (document.obj) |member| {
            if (std.mem.eql(u8, member.k, Keywords.context)) return member.v;
        }
        return Error.InvalidRemoteContext;
    }

    /// `processContext` for a context that may be part of another one.
    ///
    /// A term that is protected in `active_context` can only be defined again
    /// with the same definition. Property-scoped contexts, which JSON-LD 1.1
    /// exempts from this, are not supported, so there is no exception.
    fn processContextPart(
        self: *Self,
        active_context: *Context,
        local_context: json.Value,
        part: ContextPart,
        depth: u32,
    ) (Error || std.mem.Allocator.Error)!*Context {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;

        // Charged before the copy, first by number and then by size, because
        // finding the size reads every term. Copying a term allocates several
        // times.
        try self.spend(1 + 2 * @as(usize, active_context.terms.count()), 0);
        try self.spend(0, active_context.textLen());
        const result = try active_context.clone();
        // NEW-004: `result` is a disposable clone of `active_context` that this
        // function owns until it is either returned or superseded. The `.arr`
        // and `.str` branches reassign the live context as they iterate/recurse
        // and free the prior one in place; `errdefer_target` tracks whichever
        // context is currently live so this error cleanup frees it exactly once
        // and never double-frees a context already freed in-loop. On the success
        // path this errdefer never fires (it is error-only) and the final live
        // context is handed to the caller.
        var errdefer_target = result;
        errdefer {
            errdefer_target.deinit();
            self.allocator.destroy(errdefer_target);
        }

        switch (local_context) {
            .null => {
                var terms = active_context.terms.valueIterator();
                while (terms.next()) |term_def| {
                    if (term_def.protected) return Error.InvalidContextNullification;
                }
                // Reset to empty context
                result.deinit();
                result.* = Context.init(self.allocator);
            },
            .str => |s| {
                // Context is a URL - load it via the document loader.
                //
                // Guard against resolution cycles: a loader that returns a
                // (directly or transitively) self-referential context would
                // otherwise recurse forever. Track URLs currently being
                // resolved and fail with RecursiveContext on re-entry.
                const url = try self.contextUrl(s, part);
                defer self.allocator.free(url);
                if (self.resolving_contexts.contains(url)) {
                    return Error.RecursiveContext;
                }

                const loader = self.options.document_loader orelse
                    return Error.ContextNotLoaded;
                try self.spend(remote_context_cost, 0);
                const loaded = try remoteContext(loader(url) orelse return Error.ContextNotLoaded);

                try self.resolving_contexts.put(url, {});
                defer _ = self.resolving_contexts.remove(url);

                // NEW-004: the recursive call CLONES `result` (it does not
                // consume it), so `result` would be orphaned/leaked the same
                // way the `.arr` seed was. The recursive call needs `result`
                // live for its internal clone, so we cannot free `result`
                // first. Capture the recursive result, then free the now-dead
                // seed `result` and return.
                //
                // On the error path the recursive call propagates before
                // `processed` is bound; the function-level errdefer (which
                // still targets `result`) frees the seed exactly once -- no
                // double-free, because `result` is freed below ONLY on the
                // success path where the errdefer never fires.
                const processed = try self.processContextPart(result, loaded, .{
                    .importing_protected = part.importing_protected,
                    .remote = true,
                    .url = url,
                }, depth + 1);
                result.deinit();
                self.allocator.destroy(result);
                return processed;
            },
            .obj => |obj| {
                var protected = part.importing_protected orelse try protectedMember(obj);

                // JSON-LD 1.1 @import (Section 4.1.2): resolve the referenced
                // context and merge it BEFORE processing the rest of this
                // context object. Must be handled first so local definitions
                // override imported ones. We do not silently drop @import.
                for (obj) |member| {
                    if (std.mem.eql(u8, member.k, Keywords.import_kw)) {
                        // A non-string @import value is invalid and must not be
                        // silently dropped (NQUAL-007). @import must reference a
                        // context by IRI string; anything else is unresolvable.
                        if (member.v != .str) return Error.ContextImportFailed;
                        const import_url = try self.contextUrl(member.v.str, part);
                        defer self.allocator.free(import_url);

                        // Guard against @import cycles using the same set used
                        // for URL-valued contexts.
                        if (self.resolving_contexts.contains(import_url)) {
                            return Error.RecursiveContext;
                        }

                        const loader = self.options.document_loader orelse
                            return Error.ContextImportFailed;
                        try self.spend(remote_context_cost, 0);
                        const imported = try remoteContext(loader(import_url) orelse
                            return Error.ContextImportFailed);
                        if (imported != .obj) return Error.InvalidRemoteContext;

                        try self.resolving_contexts.put(import_url, {});
                        defer _ = self.resolving_contexts.remove(import_url);

                        // Merge the imported context into `result` in place by
                        // processing it, then swapping the processed context's
                        // contents for `result`'s.
                        const merged = try self.processContextPart(result, imported, .{
                            .importing_protected = protected,
                            .remote = part.remote,
                            .url = import_url,
                        }, depth + 1);
                        result.deinit();
                        result.* = merged.*;
                        self.allocator.destroy(merged);
                        if (protected == null) protected = try protectedMember(imported.obj);
                    }
                }

                // Process context definition. The terms come after everything
                // that their IRIs may depend on.
                var pending: PendingTerms = .{
                    .previous = active_context,
                    .protected = protected orelse false,
                    .definitions = string_map.Map(json.Value).init(self.allocator),
                    .defined = string_map.Map(bool).init(self.allocator),
                };
                defer pending.definitions.deinit();
                defer pending.defined.deinit();
                var vocab_value: ?json.Value = null;
                for (obj) |member| {
                    // Every member may copy its text into the context.
                    try self.spend(1, member.k.len);
                    if (member.v == .str) try self.spend(0, member.v.str.len);
                    if (std.mem.eql(u8, member.k, Keywords.version)) {
                        // Handle @version
                        continue;
                    } else if (std.mem.eql(u8, member.k, Keywords.import_kw)) {
                        // Already handled above.
                        continue;
                    } else if (std.mem.eql(u8, member.k, Keywords.propagate)) {
                        // True is the default.
                        if (member.v != .bool or !member.v.bool) return Error.ScopedContextNotSupported;
                    } else if (std.mem.eql(u8, member.k, Keywords.base)) {
                        // Handle @base
                        if (part.remote) continue;
                        if (member.v == .str) {
                            const base = try resolveIri(self.allocator, result.base orelse self.options.base, member.v.str);
                            defer if (base) |b| self.allocator.free(b);
                            try self.setText(&result.base, base orelse member.v.str);
                        } else if (member.v == .null) {
                            // No base, not even that of the options
                            try self.setText(&result.base, "");
                        } else return Error.ExpansionUnsupported;
                    } else if (std.mem.eql(u8, member.k, Keywords.vocab)) {
                        // Handled below: it can be relative to @base.
                        vocab_value = member.v;
                    } else if (std.mem.eql(u8, member.k, Keywords.language)) {
                        // Handle @language
                        if (member.v == .str) {
                            try self.setText(&result.language, member.v.str);
                        } else if (member.v == .null) {
                            clearText(self.allocator, &result.language);
                        } else return Error.ExpansionUnsupported;
                    } else if (std.mem.eql(u8, member.k, Keywords.direction)) {
                        // Handle @direction
                        result.direction = try directionOf(member.v);
                    } else if (!Keywords.isKeyword(member.k)) {
                        try pending.definitions.put(member.k, member.v);
                    }
                }
                if (vocab_value) |value| if (value == .str) {
                    const vocab = try self.expandMapping(result, value.str, null, null, depth);
                    defer self.allocator.free(vocab);
                    const base = result.base orelse self.options.base;
                    try self.spend(1, optionalLen(base));
                    const absolute = if (std.mem.startsWith(u8, vocab, "_:")) null else try resolveIri(self.allocator, base, vocab);
                    defer if (absolute) |iri| self.allocator.free(iri);
                    try self.setText(&result.vocab, absolute orelse vocab);
                } else if (value == .null) {
                    clearText(self.allocator, &result.vocab);
                } else return Error.ExpansionUnsupported;
                for (obj) |member| {
                    if (!Keywords.isKeyword(member.k)) try self.defineTerm(result, &pending, member.k, depth);
                }
            },
            .arr => |arr| {
                // Process array of contexts in order.
                //
                // NEW-004: each recursive `processContext` CLONES `current`
                // (it does not consume it), so after every iteration the prior
                // `current` is orphaned and must be freed -- including the seed
                // clone `result` on the first iteration. The old `if (i > 0)`
                // guard skipped freeing the seed, leaking one Context per call.
                //
                // To avoid double-freeing with the function-level errdefer we
                // advance `errdefer_target` to the new live context BEFORE
                // freeing the old one: if `processContext` below errors on a
                // later iteration, the errdefer frees only the still-live
                // `current` (already freed seeds are no longer referenced).
                var current = result;
                for (arr) |ctx| {
                    const processed = try self.processContextPart(current, ctx, part, depth + 1);
                    // `processed` is now the live context; make the errdefer
                    // target it, then free the superseded `current`.
                    errdefer_target = processed;
                    current.deinit();
                    self.allocator.destroy(current);
                    current = processed;
                }
                return current;
            },
            else => return Error.ExpansionUnsupported,
        }

        return result;
    }

    /// The terms of one context while they are defined.
    const PendingTerms = struct {
        /// The active context, whose protected terms must keep their
        /// definitions. Not the one the terms are added to: a context may
        /// override the terms it imports.
        previous: *const Context,
        /// The `@protected` of the context
        protected: bool,
        definitions: string_map.Map(json.Value),
        /// False while the definition of a term is being processed
        defined: string_map.Map(bool),
    };

    /// Define `term` in `context`, if `pending` has a definition for it.
    fn defineTerm(self: *Self, context: *Context, pending: *PendingTerms, term: []const u8, depth: u32) (Error || std.mem.Allocator.Error)!void {
        const definition = pending.definitions.get(term) orelse return;
        if (pending.defined.get(term)) |done| return if (done) {} else Error.CyclicIriMapping;
        // Terms can depend on each other in a long chain.
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;
        try pending.defined.put(term, false);
        try self.createTermDefinition(context, pending.previous, term, definition, pending.protected, pending, depth + 1);
        try pending.defined.put(term, true);
    }

    /// Expand `value`, an IRI in a context, by the terms and the vocabulary of
    /// `context`, first defining those terms in `pending` that it depends on.
    /// `term` is the one that `value` defines, if any. Owned by the caller.
    fn expandMapping(
        self: *Self,
        context: *Context,
        value: []const u8,
        term: ?[]const u8,
        pending: ?*PendingTerms,
        depth: u32,
    ) (Error || std.mem.Allocator.Error)![]const u8 {
        const a = self.allocator;
        try self.spend(1, value.len);
        if (Keywords.isKeyword(value)) return a.dupe(u8, value);

        if (term == null or !std.mem.eql(u8, term.?, value)) {
            if (pending) |p| try self.defineTerm(context, p, value, depth);
            if (context.terms.get(value)) |def| {
                if (def.iri) |iri| {
                    try self.spend(0, iri.len);
                    return a.dupe(u8, iri);
                }
            }
        }
        if (splitCompactIri(value)) |parts| {
            if (pending) |p| try self.defineTerm(context, p, parts.prefix, depth);
            if (context.terms.get(parts.prefix)) |def| {
                if (def.prefix and def.iri != null) {
                    try self.spend(0, def.iri.?.len);
                    return std.mem.concat(a, u8, &.{ def.iri.?, parts.suffix });
                }
            }
            return a.dupe(u8, value);
        }
        const vocab = context.vocab orelse return a.dupe(u8, value);
        if (std.mem.indexOfScalar(u8, value, ':') != null) return a.dupe(u8, value);
        try self.spend(0, vocab.len);
        return std.mem.concat(a, u8, &.{ vocab, value });
    }

    fn clearText(a: std.mem.Allocator, field: *?[]const u8) void {
        if (field.*) |old| a.free(old);
        field.* = null;
    }

    /// Replace the text in `field` by a copy of `text`. On failure `field` keeps
    /// what it has, so its owner can still free it.
    fn setText(self: *Self, field: *?[]const u8, text: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, text);
        if (field.*) |old| self.allocator.free(old);
        field.* = copy;
    }

    /// The value of `@protected` in `members`, or null if there is none.
    fn protectedMember(members: []const json.Member) Error!?bool {
        for (members) |member| {
            if (!std.mem.eql(u8, member.k, Keywords.protected)) continue;
            return if (member.v == .bool) member.v.bool else Error.InvalidProtectedValue;
        }
        return null;
    }

    /// Define `term` in `context`. `previous_context` is the context before the
    /// current one, whose protected terms must keep their definitions.
    fn createTermDefinition(
        self: *Self,
        context: *Context,
        previous_context: *const Context,
        term: []const u8,
        definition: json.Value,
        protected_default: bool,
        pending: ?*PendingTerms,
        depth: u32,
    ) (Error || std.mem.Allocator.Error)!void {
        const protected_previous: ?TermDefinition = if (previous_context.getTerm(term)) |previous|
            (if (previous.protected) previous else null)
        else
            null;
        var term_def = TermDefinition.init();
        term_def.protected = protected_default;
        // Partial-build leak guard (NASR/OOM): the fields below (iri /
        // type_mapping / language) are duped incrementally. If any later dupe --
        // or the `key` dupe / `terms.put` at the end -- fails, free the
        // already-duped fields. `TermDefinition.deinit` frees exactly those owned
        // slices. errdefer does NOT fire on the early `.null`/`else` returns
        // (those return normally), and on the success path ownership of
        // `term_def` moves into the map before this scope exits, so the cleanup
        // only runs on the OOM/error unwind.
        errdefer term_def.deinit(self.allocator);

        switch (definition) {
            .null => {
                // Null removes the term. What is left is a definition without
                // an IRI, so that `@vocab` does not apply to the term.
                if (protected_previous != null) return Error.ProtectedTermRedefinition;
            },
            .str => |s| {
                // Simple term definition - just an IRI mapping. The term is a
                // prefix if the IRI ends in a delimiter.
                const iri = try self.expandMapping(context, s, term, pending, depth);
                term_def.iri = iri;
                term_def.prefix = iri.len > 0 and std.mem.indexOfScalar(u8, ":/?#[]@", iri[iri.len - 1]) != null and
                    std.mem.indexOfAny(u8, term, ":/") == null;
            },
            .obj => |obj| {
                // Full term definition
                term_def.protected = try protectedMember(obj) orelse protected_default;
                var has_id = false;
                for (obj) |member| {
                    try self.spend(1, if (member.v == .str) member.v.str.len else 0);
                    if (std.mem.eql(u8, member.k, Keywords.context)) return Error.ScopedContextNotSupported;
                    if (std.mem.eql(u8, member.k, Keywords.id)) {
                        has_id = true;
                        if (member.v == .str) {
                            const iri = try self.expandMapping(context, member.v.str, term, pending, depth);
                            defer self.allocator.free(iri);
                            try self.setText(&term_def.iri, iri);
                        } else if (member.v == .null) {
                            clearText(self.allocator, &term_def.iri);
                        } else return Error.ExpansionUnsupported;
                    } else if (std.mem.eql(u8, member.k, Keywords.type_kw)) {
                        if (member.v != .str) return Error.ExpansionUnsupported;
                        const datatype = try self.expandMapping(context, member.v.str, term, pending, depth);
                        defer self.allocator.free(datatype);
                        try self.setText(&term_def.type_mapping, datatype);
                    } else if (std.mem.eql(u8, member.k, Keywords.language)) {
                        if (member.v == .str) {
                            try self.setText(&term_def.language, member.v.str);
                        } else if (member.v == .null) {
                            // No language, whatever the default is
                            try self.setText(&term_def.language, "");
                        } else return Error.ExpansionUnsupported;
                    } else if (std.mem.eql(u8, member.k, Keywords.direction)) {
                        term_def.direction = try directionOf(member.v);
                        term_def.no_direction = term_def.direction == null;
                    } else if (std.mem.eql(u8, member.k, Keywords.container)) {
                        const containers = if (member.v == .arr) member.v.arr else &[_]json.Value{member.v};
                        for (containers) |name| {
                            const container = if (name == .str) self.parseContainerType(name.str) else .none;
                            if (container == .none and name != .null) term_def.unsupported = true;
                            // `@set` can stand next to another container.
                            if (term_def.container == .none or term_def.container == .set) {
                                term_def.container = container;
                            } else if (container != .set) {
                                term_def.unsupported = true;
                            }
                        }
                    } else if (std.mem.eql(u8, member.k, Keywords.reverse)) {
                        term_def.reverse = member.v == .bool and member.v.bool;
                        if (member.v != .bool) term_def.unsupported = true;
                    } else if (std.mem.eql(u8, member.k, Keywords.nest) or std.mem.eql(u8, member.k, Keywords.index)) {
                        term_def.unsupported = true;
                    } else if (std.mem.eql(u8, member.k, Keywords.prefix)) {
                        if (member.v != .bool) return Error.ExpansionUnsupported;
                        term_def.prefix = member.v.bool;
                    }
                }

                // If no @id, use term as IRI
                if (!has_id) term_def.iri = try self.expandMapping(context, term, term, pending, depth);
            },
            else => return Error.ExpansionUnsupported,
        }

        if (protected_previous) |previous| {
            if (!previous.sameExceptProtected(&term_def)) return Error.ProtectedTermRedefinition;
            // Keep the previous definition, and with it the protection.
            term_def.deinit(self.allocator);
            return;
        }

        // A later definition replaces the earlier one.
        if (context.terms.getPtr(term)) |existing| {
            existing.deinit(self.allocator);
            existing.* = term_def;
            return;
        }

        const key = try self.allocator.dupe(u8, term);
        // If the map insertion fails, free the just-duped key (the `term_def`
        // errdefer above frees its fields). On success, ownership of both `key`
        // and `term_def` moves into the map.
        errdefer self.allocator.free(key);
        try context.terms.put(key, term_def);
    }

    fn parseContainerType(self: *Self, value: []const u8) TermDefinition.ContainerType {
        _ = self;
        if (std.mem.eql(u8, value, Keywords.list)) return .list;
        if (std.mem.eql(u8, value, Keywords.set)) return .set;
        if (std.mem.eql(u8, value, Keywords.index)) return .index;
        if (std.mem.eql(u8, value, Keywords.language)) return .language;
        if (std.mem.eql(u8, value, Keywords.id)) return .id;
        if (std.mem.eql(u8, value, Keywords.graph)) return .graph;
        if (std.mem.eql(u8, value, Keywords.type_kw)) return .type_kw;
        return .none;
    }

    // =========================================================================
    // Compaction Algorithm (Section 5.3)
    // =========================================================================

    /// Compact a JSON-LD document: IRIs become terms and compact IRIs of
    /// `context`. The result does not contain `context`; read with it, it means
    /// the same as the document.
    ///
    /// Terms that would change their values, such as reverse terms or those with
    /// a container other than `@set`, are not used. Fails with
    /// `Error.ExpansionUnsupported` if `context` would change the meaning of a
    /// name that has no other form, such as one that is no IRI.
    pub fn compact(self: *Self, document: json.Value, context: json.Value) !json.Value {
        self.resetBudget();
        return self.compactDocument(document, context);
    }

    /// `compact` within the budget of the current call.
    fn compactDocument(self: *Self, document: json.Value, context: json.Value) !json.Value {
        // First, expand the document
        const expanded = try self.expandDocument(document);
        defer freeValue(self.allocator, expanded);

        // Process the compaction context
        const compact_context = try self.processContext(&self.active_context, context, 0);
        defer {
            compact_context.deinit();
            self.allocator.destroy(compact_context);
        }

        // Compact the expanded document
        try self.spend(compact_context.terms.count(), 0);
        var inverse = try InverseContext.init(self.allocator, compact_context);
        defer inverse.deinit(self.allocator);
        return self.compactInternal(expanded, &inverse, .{}, 0);
    }

    fn compactInternal(self: *Self, element: json.Value, context: *const InverseContext, place: Place, depth: u32) (Error || std.mem.Allocator.Error)!json.Value {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;

        switch (element) {
            .null => return element,
            .bool, .num, .str => return self.compactScalar(element, context, place),
            .arr => |arr| {
                var result: std.ArrayList(json.Value) = .empty;
                // Contents-freeing errdefer (NASR-002): free already-compacted
                // child subtrees on the error unwind, not just the buffer.
                errdefer {
                    for (result.items) |item| freeValue(self.allocator, item);
                    result.deinit(self.allocator);
                }

                for (arr) |item| {
                    const compacted = try self.compactInternal(item, context, place, depth + 1);
                    // Free the in-flight subtree if the append fails before
                    // ownership moves into `result`.
                    var owned = true;
                    errdefer if (owned) freeValue(self.allocator, compacted);
                    try result.append(self.allocator, compacted);
                    owned = false;
                }

                // Compact arrays with single element if enabled
                if (self.options.compact_arrays and result.items.len == 1) {
                    const single = result.items[0];
                    result.deinit(self.allocator);
                    return single;
                }

                return .{ .arr = try result.toOwnedSlice(self.allocator) };
            },
            .obj => |obj| {
                if (try self.compactObject(obj, context, place)) |short| return short;

                var result: std.ArrayList(json.Member) = .empty;
                // Contents-freeing errdefer (NASR-002): free each already-built
                // member's key string and compacted value subtree on the error
                // unwind before deiniting the spine.
                errdefer {
                    for (result.items) |m| {
                        self.allocator.free(m.k);
                        freeValue(self.allocator, m.v);
                    }
                    result.deinit(self.allocator);
                }

                for (obj) |member| {
                    const compacted_key = try self.compactIri(context, member.k, .key);
                    // Free the in-flight key if value compaction errors before
                    // the member is appended (ownership moves on append).
                    var key_owned = true;
                    errdefer if (key_owned) self.allocator.free(compacted_key);

                    const compacted_value = try self.compactMember(member, compacted_key, context, place, depth);
                    // Free the in-flight value if the append fails before
                    // ownership moves into `result`.
                    var value_owned = true;
                    errdefer if (value_owned) freeValue(self.allocator, compacted_value);
                    try result.append(self.allocator, .{
                        .k = compacted_key,
                        .v = compacted_value,
                    });
                    key_owned = false;
                    value_owned = false;
                }

                return .{ .obj = try result.toOwnedSlice(self.allocator) };
            },
        }
    }

    /// Compact the value of `member`, whose name becomes `key`.
    fn compactMember(self: *Self, member: json.Member, key: []const u8, context: *const InverseContext, place: Place, depth: u32) (Error || std.mem.Allocator.Error)!json.Value {
        const name = member.k;
        if (!Keywords.isKeyword(name)) {
            return self.compactInternal(member.v, context, .{ .property = true, .def = context.context.getTerm(key) }, depth + 1);
        }
        if (std.mem.eql(u8, name, Keywords.list)) return self.compactInternal(member.v, context, place, depth + 1);
        for ([_][]const u8{ Keywords.graph, Keywords.included, Keywords.reverse }) |nodes| {
            if (std.mem.eql(u8, name, nodes)) return self.compactInternal(member.v, context, .{}, depth + 1);
        }
        const is_type = std.mem.eql(u8, name, Keywords.type_kw);
        if (is_type or std.mem.eql(u8, name, Keywords.id)) return self.compactIris(member.v, context, if (is_type) .type else .id);
        // @value, @language, @direction and @index
        try self.spendCopy(member.v);
        return cloneValueDepth(self.allocator, member.v, depth + 1, self.options.max_depth);
    }

    /// A literal, as a value object if its term would change it.
    fn compactScalar(self: *Self, value: json.Value, context: *const InverseContext, place: Place) (Error || std.mem.Allocator.Error)!json.Value {
        if (place.property) {
            const text = textDefaults(place.def, context.context);
            const is_string = value == .str;
            const def: TermDefinition = place.def orelse .init();
            if (def.datatype() != null or (is_string and (def.isReference() or text.language != null or text.direction != null))) {
                return self.newObject(&.{.{ .k = Keywords.value, .v = value }}, 0);
            }
        }
        if (value == .str) try self.spend(1, value.str.len);
        return cloneValueDepth(self.allocator, value, 0, self.options.max_depth);
    }

    /// The short form of a reference or a value object, if its term gives it
    /// the same meaning.
    fn compactObject(self: *Self, obj: []const json.Member, context: *const InverseContext, place: Place) (Error || std.mem.Allocator.Error)!?json.Value {
        if (!place.property) return null;
        const def: TermDefinition = place.def orelse .init();
        if (obj.len == 1 and def.isReference()) {
            const id = memberValue(obj, Keywords.id) orelse return null;
            if (id != .str) return null;
            const vocab = std.mem.eql(u8, def.type_mapping.?, Keywords.vocab);
            return .{ .str = try self.compactIri(context, id.str, if (vocab) .type else .id) };
        }
        const value = memberValue(obj, Keywords.value) orelse return null;
        if (value == .null or value == .arr or value == .obj) return null;
        if (obj.len == 1) return try self.compactScalar(value, context, place);
        if (obj.len != 2) return null;
        const same = if (memberValue(obj, Keywords.type_kw)) |datatype|
            datatype == .str and optionalEql(def.datatype(), datatype.str)
        else if (memberValue(obj, Keywords.language)) |language| blk: {
            const text = textDefaults(place.def, context.context);
            break :blk language == .str and optionalEql(text.language, language.str) and text.direction == null and
                def.datatype() == null and !def.isReference();
        } else false;
        if (!same) return null;
        try self.spendCopy(value);
        return try cloneValueDepth(self.allocator, value, 0, self.options.max_depth);
    }

    /// Where an IRI stands: as the name of a member, a type or an identifier.
    const IriPlace = enum { key, type, id };

    fn compactIris(self: *Self, value: json.Value, context: *const InverseContext, place: IriPlace) (Error || std.mem.Allocator.Error)!json.Value {
        switch (value) {
            .str => |iri| return .{ .str = try self.compactIri(context, iri, place) },
            .arr => |iris| {
                if (self.options.compact_arrays and iris.len == 1) return self.compactIris(iris[0], context, place);
                const result = try self.allocator.alloc(json.Value, iris.len);
                var filled: usize = 0;
                errdefer {
                    for (result[0..filled]) |iri| freeValue(self.allocator, iri);
                    self.allocator.free(result);
                }
                for (result, iris) |*to, iri| {
                    if (iri != .str) return Error.ExpansionUnsupported;
                    to.* = .{ .str = try self.compactIri(context, iri.str, place) };
                    filled += 1;
                }
                return .{ .arr = result };
            },
            else => return Error.ExpansionUnsupported,
        }
    }

    fn compactIri(self: *Self, context: *const InverseContext, iri: []const u8, place: IriPlace) (Error || std.mem.Allocator.Error)![]const u8 {
        // Skipping a prefix costs far less than copying a value.
        try self.spend(1 + context.prefixes.items.len / 32, iri.len);

        // Check if IRI matches a term definition
        if (place != .id) {
            if (context.terms.get(iri)) |term| return try self.allocator.dupe(u8, term);
        }
        if (Keywords.isKeyword(iri)) return try self.allocator.dupe(u8, iri);

        // Try to create compact IRI with prefix
        if (self.options.compact_iris) {
            for (context.prefixes.items) |prefix| {
                if (!std.mem.startsWith(u8, iri, prefix.iri)) continue;
                try self.spend(1, prefix.term.len + 1 + iri.len - prefix.iri.len);
                const short = try std.mem.concat(self.allocator, u8, &.{ prefix.term, ":", iri[prefix.iri.len..] });
                errdefer self.allocator.free(short);
                if (try self.standsFor(context.context, short, iri, place)) return short;
                self.allocator.free(short);
            }
        }

        // Return IRI as-is
        if (!try self.standsFor(context.context, iri, iri, place)) return Error.ExpansionUnsupported;
        return try self.allocator.dupe(u8, iri);
    }

    /// Whether `text` stands for `iri` at this place in a document with
    /// `context`.
    fn standsFor(self: *Self, context: *const Context, text: []const u8, iri: []const u8, place: IriPlace) (Error || std.mem.Allocator.Error)!bool {
        const vocab = place != .id;
        if (vocab) {
            if (context.getTerm(text)) |def| {
                // A term without an IRI; a member with this name has no meaning,
                // as it should be for a name that is no IRI.
                if (def.iri == null) return place == .key and !isIriOrBlank(iri);
                // The term would apply, not the IRI.
                if (place == .key and !def.keepsValues()) return false;
            }
        }
        const expanded = try context.expandIri(text, vocab, false) orelse
            (if (place == .key) null else try resolveIri(self.allocator, context.base orelse self.options.base, text)) orelse
            return std.mem.eql(u8, text, iri);
        defer self.allocator.free(expanded);
        try self.spend(0, expanded.len);
        return std.mem.eql(u8, expanded, iri);
    }

    // =========================================================================
    // Flattening Algorithm (Section 5.4)
    // =========================================================================

    /// Flatten a JSON-LD document
    pub fn flatten(self: *Self, document: json.Value, context: ?json.Value) !json.Value {
        self.resetBudget();
        // First, expand the document
        const expanded = try self.expandDocument(document);
        defer freeValue(self.allocator, expanded);

        // Generate node map
        var node_map = string_map.Map(MergedNode).init(self.allocator);
        defer {
            var iter = node_map.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(self.allocator);
            }
            node_map.deinit();
        }

        defer self.reserved_labels.clearRetainingCapacity();
        try self.reserveBlankLabels(expanded, 0);
        // An object with nothing but @graph around the document is no node.
        const nodes = if (expanded == .obj and expanded.obj.len == 1 and std.mem.eql(u8, expanded.obj[0].k, Keywords.graph))
            expanded.obj[0].v
        else
            expanded;
        try self.generateNodeMap(nodes, &node_map, null, 0);

        // Create flattened output.
        //
        // PERF-010: transfer ownership of each node out of the node map instead
        // of deep-cloning it a second time. `generateNodeMap` already produced
        // an owned deep copy in the map; `take` moves that value out of its slot.
        // The key remains owned by the map (freed by the defer).
        var graph: std.ArrayList(json.Value) = .empty;
        errdefer {
            for (graph.items) |node| freeValue(self.allocator, node);
            graph.deinit(self.allocator);
        }
        try graph.ensureTotalCapacity(self.allocator, node_map.count());

        // Sorted, because the order of the map differs from process to process.
        const Entry = struct {
            label: []const u8,
            node: *MergedNode,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.label, b.label);
            }
        };
        const entries = try self.allocator.alloc(Entry, node_map.count());
        defer self.allocator.free(entries);
        var iter = node_map.iterator();
        for (entries) |*entry| {
            const node = iter.next().?;
            try self.spend(1, node.key_ptr.len);
            entry.* = .{ .label = node.key_ptr.*, .node = node.value_ptr };
        }
        std.mem.sort(Entry, entries, {}, Entry.lessThan);
        for (entries) |entry| graph.appendAssumeCapacity(try entry.node.take(self.allocator));

        const result = try self.wrapGraph(&graph);

        // Compact if context provided
        if (context) |ctx| {
            defer freeValue(self.allocator, result);
            return self.compactDocument(result, ctx);
        }

        return result;
    }

    /// Build `{"@graph": [...]}`, moving the nodes out of `graph` on success.
    fn wrapGraph(self: *Self, graph: *std.ArrayList(json.Value)) std.mem.Allocator.Error!json.Value {
        const members = try self.allocator.alloc(json.Member, 1);
        errdefer self.allocator.free(members);
        const key = try self.allocator.dupe(u8, Keywords.graph);
        errdefer self.allocator.free(key);
        members[0] = .{ .k = key, .v = .{ .arr = try graph.toOwnedSlice(self.allocator) } };
        return .{ .obj = members };
    }

    fn generateNodeMap(
        self: *Self,
        element: json.Value,
        node_map: *string_map.Map(MergedNode),
        active_graph: ?[]const u8,
        depth: u32,
    ) (Error || std.mem.Allocator.Error)!void {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;

        switch (element) {
            .arr => |arr| {
                for (arr) |item| {
                    try self.generateNodeMap(item, node_map, active_graph, depth + 1);
                }
            },
            .obj => |obj| {
                if (memberValue(obj, Keywords.value) != null) return;
                if (memberValue(obj, Keywords.list)) |items| {
                    return self.generateNodeMap(items, node_map, active_graph, depth + 1);
                }
                for ([_][]const u8{ Keywords.graph, Keywords.included, Keywords.reverse }) |name| {
                    if (memberValue(obj, name) != null) return Error.ExpansionUnsupported;
                }
                // A nested node is copied once for each node around it.
                try self.spendCopy(element);
                const label = try self.nodeLabel(obj);
                const slot = node_map.getOrPut(label) catch |err| {
                    self.allocator.free(label);
                    return err;
                };
                if (slot.found_existing) {
                    // The same node again: it has the properties of both.
                    self.allocator.free(label);
                    try slot.value_ptr.merge(self, obj, depth);
                } else {
                    // Clone the object into the node map, which owns `label` now
                    // (depth-bounded so an untrusted deeply nested node cannot
                    // overflow the stack here either).
                    slot.value_ptr.* = .{ .value = .null };
                    slot.value_ptr.value = try cloneValueDepth(self.allocator, element, depth, self.options.max_depth);
                }

                // Process nested nodes
                for (obj) |member| {
                    if (member.v == .obj or member.v == .arr) {
                        try self.generateNodeMap(member.v, node_map, active_graph, depth + 1);
                    }
                }
            },
            else => {},
        }
    }

    /// Mint a blank node label that no other node of this run has. Owned by the
    /// caller.
    fn generateBlankNodeId(self: *Self) ![]const u8 {
        // Per-instance counter (ASR-023 / GAP-009): blank node ids are
        // deterministic per processing run and free of cross-instance data
        // races, rather than sharing one module-global counter across every
        // processor instance.
        while (true) {
            var buf: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "_:b{d}", .{self.blank_node_counter}) catch unreachable;
            self.blank_node_counter += 1;
            if (!self.reserved_labels.contains(label)) return self.allocator.dupe(u8, label);
        }
    }

    /// Reserve every blank node label that occurs in `value`.
    fn reserveBlankLabels(self: *Self, value: json.Value, depth: u32) SerializeError!void {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;
        try self.spend(1, 0);
        switch (value) {
            .str => |s| if (getIriType(s) == .blank) try self.reserved_labels.put(s, {}),
            .arr => |arr| for (arr) |item| try self.reserveBlankLabels(item, depth + 1),
            .obj => |obj| for (obj) |member| {
                if (getIriType(member.k) == .blank) try self.reserved_labels.put(member.k, {});
                try self.reserveBlankLabels(member.v, depth + 1);
            },
            else => {},
        }
    }

    // =========================================================================
    // Framing Algorithm (Section 5.5)
    // =========================================================================

    /// Frame a JSON-LD document
    pub fn frame(self: *Self, document: json.Value, frame_val: json.Value) !json.Value {
        self.resetBudget();
        // First, expand the document
        const expanded = try self.expandDocument(document);
        defer freeValue(self.allocator, expanded);

        // Expand the frame
        const framing = self.options.frame_expansion;
        self.options.frame_expansion = true;
        defer self.options.frame_expansion = framing;
        const expanded_frame = try self.expandDocument(frame_val);
        defer freeValue(self.allocator, expanded_frame);

        // Frame the document
        return self.frameInternal(expanded, expanded_frame, 0);
    }

    fn frameInternal(self: *Self, input: json.Value, frame_val: json.Value, depth: u32) (Error || std.mem.Allocator.Error)!json.Value {
        if (depth > self.options.max_depth) return Error.MaxDepthExceeded;

        // Match input against frame pattern
        if (frame_val != .obj) {
            try self.spendCopy(input);
            return try cloneValueDepth(self.allocator, input, depth, self.options.max_depth);
        }

        const frame_obj = frame_val.obj;

        if (input == .arr) {
            var result: std.ArrayList(json.Value) = .empty;
            // Contents-freeing errdefer (NASR-002): free already-framed child
            // subtrees on the error unwind, not just the buffer.
            errdefer {
                for (result.items) |item| freeValue(self.allocator, item);
                result.deinit(self.allocator);
            }

            for (input.arr) |item| {
                if (try self.matchesFrame(item, frame_obj)) {
                    const framed = try self.frameInternal(item, frame_val, depth + 1);
                    errdefer freeValue(self.allocator, framed);
                    try result.append(self.allocator, framed);
                }
            }

            return .{ .arr = try result.toOwnedSlice(self.allocator) };
        }

        if (input != .obj) {
            try self.spendCopy(input);
            return try cloneValueDepth(self.allocator, input, depth, self.options.max_depth);
        }

        // Match object against frame
        if (!try self.matchesFrame(input, frame_obj)) {
            return .null;
        }
        // Values, lists and references have no properties to choose from.
        if (memberValue(input.obj, Keywords.value) != null or memberValue(input.obj, Keywords.list) != null or
            (input.obj.len == 1 and memberValue(input.obj, Keywords.id) != null))
        {
            try self.spendCopy(input);
            return try cloneValueDepth(self.allocator, input, depth, self.options.max_depth);
        }

        // Build framed result
        var result: std.ArrayList(json.Member) = .empty;
        // Contents-freeing errdefer (NASR-002): free each already-built
        // member's key string and framed value subtree on the error unwind
        // before deiniting the spine.
        errdefer {
            for (result.items) |m| {
                self.allocator.free(m.k);
                freeValue(self.allocator, m.v);
            }
            result.deinit(self.allocator);
        }

        // Include all properties from frame
        for (frame_obj) |frame_member| {
            // Find matching property in input. Several members of the frame can
            // have the same key, each with a copy of the property.
            try self.spend(1 + input.obj.len / 4, frame_member.k.len);
            for (input.obj) |input_member| {
                if (std.mem.eql(u8, frame_member.k, input_member.k)) {
                    // The identifier and the types of a node stay as they are.
                    const is_node_key = std.mem.eql(u8, frame_member.k, Keywords.id) or std.mem.eql(u8, frame_member.k, Keywords.type_kw);
                    const framed_value = try self.frameInternal(input_member.v, if (is_node_key) .null else frame_member.v, depth + 1);
                    // Free the in-flight framed value if the key dupe or append
                    // below fails before ownership moves into `result`.
                    errdefer freeValue(self.allocator, framed_value);
                    const framed_key = try self.allocator.dupe(u8, frame_member.k);
                    errdefer self.allocator.free(framed_key);
                    try result.append(self.allocator, .{
                        .k = framed_key,
                        .v = framed_value,
                    });
                    break;
                }
            }
        }

        return .{ .obj = try result.toOwnedSlice(self.allocator) };
    }

    /// Whether `value` is a node with an identifier and a type that the frame
    /// allows. Other members of a frame only choose what the output contains.
    fn matchesFrame(self: *Self, value: json.Value, frame_obj: []const json.Member) !bool {
        try self.spend(1 + frame_obj.len / 4, 0);
        if (value != .obj) return false;
        for ([_][]const u8{ Keywords.id, Keywords.type_kw }) |keyword| {
            const allowed = memberValue(frame_obj, keyword) orelse continue;
            try self.spend(value.obj.len / 4, 0);
            if (!try self.matchesAny(memberValue(value.obj, keyword), allowed)) return false;
        }
        return true;
    }

    /// Whether `value`, one IRI or a list, has one of those that a frame
    /// allows. An empty object allows anything, an empty list only no IRI.
    fn matchesAny(self: *Self, value: ?json.Value, allowed: json.Value) Error!bool {
        if (allowed == .obj) return true;
        const found = iriList(&(value orelse json.Value{ .arr = &.{} }));
        const wanted = iriList(&allowed);
        if (wanted.len == 0) return found.len == 0;
        for (wanted) |iri| {
            for (found) |other| {
                if (iri != .str or other != .str) return Error.ExpansionUnsupported;
                try self.spend(1, iri.str.len);
                if (std.mem.eql(u8, iri.str, other.str)) return true;
            }
        }
        return false;
    }

    fn iriList(value: *const json.Value) []const json.Value {
        return if (value.* == .arr) value.arr else value[0..1];
    }

    // =========================================================================
    // N-Quads Serialization (Section 9)
    // =========================================================================

    /// Convert JSON-LD to N-Quads format
    /// Note: The returned string is owned by the caller.
    ///
    /// Every node object without an `@id` gets a blank node label of its own,
    /// different from the labels in the document. Returns `Error.InvalidIri` or
    /// `Error.InvalidBlankNodeLabel` if an identifier cannot be written, rather
    /// than output in which it would read as something else.
    ///
    /// Supported are node objects, `@type`, `@graph`, value objects, `@list` and
    /// `@set`, and terms with a type, a language or the containers `@list` and
    /// `@set`. A base direction and an `@index` have no RDF form and are left
    /// out, as are properties that do not expand to an IRI. Everything else
    /// (`@reverse`, `@included`, `@nest`, `@json`, other containers) fails with
    /// `Error.NQuadsUnsupported`.
    pub fn toNQuads(self: *Self, document: json.Value) ![]const u8 {
        self.resetBudget();
        defer self.reserved_labels.clearRetainingCapacity();
        try self.reserveBlankLabels(document, 0);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);

        const writer: QuadWriter = .{ .p = self, .a = arena.allocator(), .output = &result };
        try writer.writeValue(document, &self.active_context, .{}, 0);

        return result.toOwnedSlice(self.allocator);
    }

    const SerializeError = Error || std.mem.Allocator.Error;

    /// The `@id` of a node object, or a new blank node label. Owned by the caller.
    fn nodeLabel(self: *Self, node: []const json.Member) std.mem.Allocator.Error![]const u8 {
        for (node) |member| {
            if (std.mem.eql(u8, member.k, Keywords.id) and member.v == .str) {
                return self.allocator.dupe(u8, member.v.str);
            }
        }
        return self.generateBlankNodeId();
    }

    fn writeSubjectAndPredicate(self: *Self, output: *std.ArrayList(u8), subject: []const u8, predicate: []const u8) SerializeError!void {
        try self.writeNodeTerm(output, subject);
        try output.append(self.allocator, ' ');
        try self.writeIri(output, predicate);
        try output.append(self.allocator, ' ');
    }

    /// Write a blank node label or an IRI.
    fn writeNodeTerm(self: *Self, output: *std.ArrayList(u8), id: []const u8) SerializeError!void {
        if (!std.mem.startsWith(u8, id, "_:")) return self.writeIri(output, id);
        if (!isBlankNodeLabel(id)) return Error.InvalidBlankNodeLabel;
        try self.spend(0, id.len);
        try output.appendSlice(self.allocator, id);
    }

    fn writeIri(self: *Self, output: *std.ArrayList(u8), iri: []const u8) SerializeError!void {
        if (!isIriText(iri)) return Error.InvalidIri;
        try self.spend(0, iri.len);
        try output.append(self.allocator, '<');
        try output.appendSlice(self.allocator, iri);
        try output.append(self.allocator, '>');
    }

    /// Escape a literal as canonical N-Quads does: a short escape where there is
    /// one, `\u00XX` for every other control character.
    fn escapeNQuadsString(self: *Self, output: *std.ArrayList(u8), s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                0x08 => try output.appendSlice(self.allocator, "\\b"),
                '\t' => try output.appendSlice(self.allocator, "\\t"),
                '\n' => try output.appendSlice(self.allocator, "\\n"),
                0x0C => try output.appendSlice(self.allocator, "\\f"),
                '\r' => try output.appendSlice(self.allocator, "\\r"),
                '"' => try output.appendSlice(self.allocator, "\\\""),
                '\\' => try output.appendSlice(self.allocator, "\\\\"),
                0x00...0x07, 0x0B, 0x0E...0x1F, 0x7F => {
                    const hex = "0123456789ABCDEF";
                    try output.appendSlice(self.allocator, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xF] });
                },
                else => try output.append(self.allocator, c),
            }
        }
    }
};

/// Writes the quads of a document. Reads the document itself and not its
/// expanded form, which has neither types nor languages of terms.
const QuadWriter = struct {
    p: *Processor,
    /// An arena, for IRIs and labels
    a: std.mem.Allocator,
    output: *std.ArrayList(u8),

    const WriteError = Processor.SerializeError;
    const xsd = "http://www.w3.org/2001/XMLSchema#";
    const rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";

    /// What a value belongs to.
    const Place = struct {
        link: union(enum) {
            /// Nothing: the value is at the top level or in a graph.
            none,
            /// It is the object of this statement.
            property: struct { subject: []const u8, predicate: []const u8 },
            list: *List,
        } = .none,
        graph: ?[]const u8 = null,
        /// The definition of the term it is a value of
        def: ?TermDefinition = null,
    };

    /// An RDF list as far as it is written.
    const List = struct {
        head: []const u8 = rdf ++ "nil",
        last: ?[]const u8 = null,
    };

    const Object = union(enum) {
        node: []const u8,
        literal: struct { value: []const u8, datatype: ?[]const u8 = null, language: ?[]const u8 = null },
    };

    /// What a member of an object is: a keyword, or a property.
    const Key = struct { iri: []const u8, def: ?TermDefinition = null };

    fn writeValue(self: QuadWriter, v: json.Value, ctx: *Context, place: Place, depth: u32) WriteError!void {
        if (depth > self.p.options.max_depth) return Error.MaxDepthExceeded;
        try self.p.spend(1, 0);
        switch (v) {
            .null => {},
            // An array in a list is a list as well.
            .arr => |items| if (place.link == .list)
                try self.writeList(items, ctx, place, depth)
            else for (items) |item| {
                try self.writeValue(item, ctx, place, depth + 1);
            },
            .obj => |obj| try self.writeObject(obj, ctx, place, depth),
            .bool, .num, .str => try self.writeScalar(v, ctx, place),
        }
    }

    fn writeObject(self: QuadWriter, obj: []const json.Member, parent: *Context, place: Place, depth: u32) WriteError!void {
        var ctx = parent;
        defer if (ctx != parent) {
            ctx.deinit();
            self.p.allocator.destroy(ctx);
        };
        for (obj) |member| {
            if (!std.mem.eql(u8, member.k, Keywords.context)) continue;
            ctx = try self.p.processContext(parent, member.v, depth + 1);
            break;
        }

        const keys = try self.a.alloc(?Key, obj.len);
        for (keys, obj) |*key, member| key.* = try self.expandKey(member.k, ctx);

        if (try find(obj, keys, Keywords.value)) |v| return self.writeValueObject(v, obj, keys, ctx, place);
        if (try find(obj, keys, Keywords.list)) |v| {
            try allowOnly(keys, &.{ Keywords.list, Keywords.index, Keywords.context });
            return self.writeList(if (v == .arr) v.arr else &.{v}, ctx, place, depth);
        }
        if (try find(obj, keys, Keywords.set)) |v| {
            try allowOnly(keys, &.{ Keywords.set, Keywords.index, Keywords.context });
            const items = if (v == .arr) v.arr else &[_]json.Value{v};
            for (items) |item| try self.writeValue(item, ctx, place, depth + 1);
            return;
        }
        try self.writeNode(obj, keys, ctx, place, depth);
    }

    fn writeNode(self: QuadWriter, obj: []const json.Member, keys: []const ?Key, ctx: *Context, place: Place, depth: u32) WriteError!void {
        const subject = if (try find(obj, keys, Keywords.id)) |id|
            (if (id == .str) try self.expandIri(id.str, ctx, false) else return Error.InvalidIri)
        else
            try self.newLabel();

        // An object with nothing but @graph around a document is no node.
        const is_wrapper = place.link == .none and place.graph == null and for (keys) |key| {
            if (key != null and !isOneOf(key.?.iri, &.{ Keywords.graph, Keywords.context, Keywords.index })) break false;
        } else true;
        if (!is_wrapper) try self.add(place, .{ .node = subject });

        for (obj, keys) |member, maybe_key| {
            const key = maybe_key orelse continue;
            if (isOneOf(key.iri, &.{ Keywords.id, Keywords.context, Keywords.index })) continue;
            if (std.mem.eql(u8, key.iri, Keywords.graph)) {
                try self.writeValue(member.v, ctx, .{ .graph = if (is_wrapper) null else subject }, depth + 1);
                continue;
            }
            if (std.mem.eql(u8, key.iri, Keywords.type_kw)) {
                const types = if (member.v == .arr) member.v.arr else &[_]json.Value{member.v};
                for (types) |name| {
                    if (name != .str) return Error.NQuadsUnsupported;
                    try self.writeQuad(subject, rdf ++ "type", .{ .node = try self.expandIri(name.str, ctx, true) }, place.graph);
                }
                continue;
            }
            if (Keywords.isKeyword(key.iri)) return Error.NQuadsUnsupported;
            // Only generalized RDF has blank nodes as predicates.
            if (std.mem.startsWith(u8, key.iri, "_:")) {
                if (self.p.options.produce_generalized_rdf) return Error.NQuadsUnsupported;
                continue;
            }
            if (!hasScheme(key.iri)) return Error.InvalidIri;

            const inner: Place = .{
                .link = .{ .property = .{ .subject = subject, .predicate = key.iri } },
                .graph = place.graph,
                .def = key.def,
            };
            const container = if (key.def) |def| def.container else .none;
            switch (container) {
                .none, .set => try self.writeValue(member.v, ctx, inner, depth + 1),
                .list => if (member.v == .null or try self.isListObject(member.v, ctx))
                    try self.writeValue(member.v, ctx, inner, depth + 1)
                else
                    try self.writeList(if (member.v == .arr) member.v.arr else &.{member.v}, ctx, inner, depth + 1),
                else => return Error.NQuadsUnsupported,
            }
        }
    }

    /// Whether `v` is an object with an `@list`.
    fn isListObject(self: QuadWriter, v: json.Value, ctx: *Context) WriteError!bool {
        if (v != .obj) return false;
        for (v.obj) |member| {
            const key = try self.expandKey(member.k, ctx) orelse continue;
            if (std.mem.eql(u8, key.iri, Keywords.list)) return true;
        }
        return false;
    }

    fn writeList(self: QuadWriter, items: []const json.Value, ctx: *Context, place: Place, depth: u32) WriteError!void {
        // Not a value of anything
        if (place.link == .none) return;
        var written: List = .{};
        for (items) |item| {
            try self.writeValue(item, ctx, .{ .link = .{ .list = &written }, .graph = place.graph, .def = place.def }, depth + 1);
        }
        if (written.last) |last| try self.writeQuad(last, rdf ++ "rest", .{ .node = rdf ++ "nil" }, place.graph);
        try self.add(place, .{ .node = written.head });
    }

    fn writeValueObject(self: QuadWriter, v: json.Value, obj: []const json.Member, keys: []const ?Key, ctx: *Context, place: Place) WriteError!void {
        try allowOnly(keys, &.{ Keywords.value, Keywords.type_kw, Keywords.language, Keywords.direction, Keywords.index, Keywords.context });
        const datatype = try self.optionalString(try find(obj, keys, Keywords.type_kw));
        const language = try self.optionalString(try find(obj, keys, Keywords.language));
        if (v == .null) return;
        if (language != null and (datatype != null or v != .str)) return Error.NQuadsUnsupported;
        const datatype_iri = if (datatype) |name| try self.expandIri(name, ctx, true) else null;
        try self.addLiteral(place, v, datatype_iri, language);
    }

    /// A value that a term may give a type or a language.
    fn writeScalar(self: QuadWriter, v: json.Value, ctx: *Context, place: Place) WriteError!void {
        if (place.link == .none) return;
        var language = ctx.language;
        if (place.def) |def| {
            if (def.type_mapping) |mapping| {
                const vocab = std.mem.eql(u8, mapping, Keywords.vocab);
                if (vocab or std.mem.eql(u8, mapping, Keywords.id)) {
                    if (v == .str) return self.add(place, .{ .node = try self.expandIri(v.str, ctx, vocab) });
                } else if (!std.mem.eql(u8, mapping, Keywords.none)) {
                    return self.addLiteral(place, v, mapping, null);
                }
            }
            if (def.language) |own| language = if (own.len > 0) own else null;
        }
        try self.addLiteral(place, v, null, if (v == .str) language else null);
    }

    fn addLiteral(self: QuadWriter, place: Place, v: json.Value, datatype: ?[]const u8, language: ?[]const u8) WriteError!void {
        if (datatype) |iri| if (!hasScheme(iri)) return if (Keywords.isKeyword(iri)) Error.NQuadsUnsupported else Error.InvalidIri;
        if (language) |tag| {
            try self.p.spend(0, tag.len);
            if (!isLanguageTag(tag)) return Error.NQuadsUnsupported;
        }
        try self.add(place, .{
            .literal = switch (v) {
                .str => |s| .{ .value = s, .datatype = datatype, .language = language },
                .bool => |b| .{ .value = if (b) "true" else "false", .datatype = datatype orelse xsd ++ "boolean" },
                .num => |n| blk: {
                    for (n.digits) |c| if (!std.ascii.isDigit(c)) return Error.NQuadsUnsupported;
                    const is_double = if (datatype) |iri| std.mem.eql(u8, iri, xsd ++ "double") else false;
                    // Integers have at most 21 digits.
                    const parts = number_mod.split(n);
                    if (!is_double and parts.isInteger() and @as(i64, @intCast(parts.len())) + parts.exp <= 21) {
                        break :blk .{ .value = try self.formatInteger(parts), .datatype = datatype orelse xsd ++ "integer" };
                    }
                    break :blk .{ .value = try self.formatDouble(n), .datatype = datatype orelse xsd ++ "double" };
                },
                .null, .arr, .obj => return Error.NQuadsUnsupported,
            },
        });
    }

    fn formatInteger(self: QuadWriter, n: number_mod.Parts) WriteError![]const u8 {
        if (n.sign == 0) return "0";
        const zeros = "0" ** 21;
        return std.mem.concat(self.a, u8, &.{ if (n.sign < 0) "-" else "", n.int, n.frac, zeros[0..@intCast(n.exp)] });
    }

    /// The canonical form of an xsd:double, such as 2.5E0.
    fn formatDouble(self: QuadWriter, n: json.Number) WriteError![]const u8 {
        try self.p.spend(1, n.digits.len);
        const text = try std.fmt.allocPrint(self.a, "{s}{s}e{d}", .{ if (n.sign < 0) "-" else "", n.digits, n.exp10 });
        const value = std.fmt.parseFloat(f64, text) catch return Error.NQuadsUnsupported;
        if (!std.math.isFinite(value)) return Error.NQuadsUnsupported;
        const long = try std.fmt.allocPrint(self.a, "{e:.15}", .{value});
        const e = std.mem.indexOfScalar(u8, long, 'e').?;
        var mantissa = std.mem.trimEnd(u8, long[0..e], "0");
        // One digit after the point stays.
        if (mantissa[mantissa.len - 1] == '.') mantissa = long[0 .. mantissa.len + 1];
        return std.mem.concat(self.a, u8, &.{ mantissa, "E", long[e + 1 ..] });
    }

    /// Write what links `object` to its place.
    fn add(self: QuadWriter, place: Place, object: Object) WriteError!void {
        switch (place.link) {
            .none => {},
            .property => |property| try self.writeQuad(property.subject, property.predicate, object, place.graph),
            .list => |list| {
                const cell = try self.newLabel();
                if (list.last) |last| {
                    try self.writeQuad(last, rdf ++ "rest", .{ .node = cell }, place.graph);
                } else {
                    list.head = cell;
                }
                list.last = cell;
                try self.writeQuad(cell, rdf ++ "first", object, place.graph);
            },
        }
    }

    fn writeQuad(self: QuadWriter, subject: []const u8, predicate: []const u8, object: Object, graph: ?[]const u8) WriteError!void {
        const p = self.p;
        try p.spend(1, 0);
        try p.writeSubjectAndPredicate(self.output, subject, predicate);
        switch (object) {
            .node => |id| try p.writeNodeTerm(self.output, id),
            .literal => |literal| {
                try p.spend(0, literal.value.len);
                try self.output.append(p.allocator, '"');
                try p.escapeNQuadsString(self.output, literal.value);
                try self.output.append(p.allocator, '"');
                if (literal.language) |tag| {
                    try p.spend(0, tag.len);
                    try self.output.append(p.allocator, '@');
                    try self.output.appendSlice(p.allocator, tag);
                } else if (literal.datatype) |iri| {
                    // This one goes without saying.
                    if (!std.mem.eql(u8, iri, xsd ++ "string")) {
                        try self.output.appendSlice(p.allocator, "^^");
                        try p.writeIri(self.output, iri);
                    }
                }
            },
        }
        if (graph) |name| {
            try self.output.append(p.allocator, ' ');
            try p.writeNodeTerm(self.output, name);
        }
        try self.output.appendSlice(p.allocator, " .\n");
    }

    fn newLabel(self: QuadWriter) WriteError![]const u8 {
        const label = try self.p.generateBlankNodeId();
        defer self.p.allocator.free(label);
        return self.a.dupe(u8, label);
    }

    /// What `name` stands for as the key of a member. Null if the member has no
    /// meaning: a term without an IRI, or a relative one without a vocabulary.
    fn expandKey(self: QuadWriter, name: []const u8, ctx: *const Context) WriteError!?Key {
        try self.p.spend(1, name.len);
        if (ctx.terms.get(name)) |def| {
            if (def.unsupported or def.reverse) return Error.NQuadsUnsupported;
            const iri = def.iri orelse return null;
            if (Keywords.isKeyword(iri) and !Keywords.isValidKeyword(iri)) return Error.NQuadsUnsupported;
            return .{ .iri = try self.checkLabel(iri), .def = def };
        }
        if (Keywords.isKeyword(name)) {
            return if (Keywords.isValidKeyword(name)) .{ .iri = name } else Error.NQuadsUnsupported;
        }
        if (try self.expandCompact(name, ctx)) |iri| return .{ .iri = iri };
        const vocab = ctx.vocab orelse return null;
        try self.p.spend(0, vocab.len);
        return .{ .iri = try std.mem.concat(self.a, u8, &.{ vocab, name }) };
    }

    /// Expand the identifier of a node or, with `vocab`, of a type.
    fn expandIri(self: QuadWriter, name: []const u8, ctx: *const Context, vocab: bool) WriteError![]const u8 {
        try self.p.spend(1, name.len);
        if (vocab) {
            if (ctx.terms.get(name)) |def| {
                const iri = def.iri orelse return Error.InvalidIri;
                if (Keywords.isKeyword(iri)) return Error.NQuadsUnsupported;
                _ = try self.checkLabel(iri);
                return if (std.mem.startsWith(u8, iri, "_:") or hasScheme(iri)) iri else Error.InvalidIri;
            }
        }
        if (Keywords.isKeyword(name)) return Error.NQuadsUnsupported;
        if (try self.expandCompact(name, ctx)) |iri| {
            return if (std.mem.startsWith(u8, iri, "_:") or hasScheme(iri)) iri else Error.InvalidIri;
        }
        if (vocab) if (ctx.vocab) |prefix| {
            try self.p.spend(0, prefix.len);
            const iri = try std.mem.concat(self.a, u8, &.{ prefix, name });
            return if (hasScheme(iri)) iri else Error.InvalidIri;
        };
        const base = ctx.base orelse self.p.options.base;
        try self.p.spend(1, optionalLen(base));
        return try resolveIri(self.a, base, name) orelse Error.InvalidIri;
    }

    /// Refuse a blank node label that a context has made and the document does
    /// not contain: a new label could be the same.
    fn checkLabel(self: QuadWriter, iri: []const u8) Error![]const u8 {
        if (std.mem.startsWith(u8, iri, "_:") and !self.p.reserved_labels.contains(iri)) return Error.NQuadsUnsupported;
        return iri;
    }

    /// Expand `name` if it has a prefix or is an IRI or a blank node label.
    fn expandCompact(self: QuadWriter, name: []const u8, ctx: *const Context) WriteError!?[]const u8 {
        if (std.mem.startsWith(u8, name, "_:")) return name;
        if (splitCompactIri(name)) |parts| {
            if (ctx.terms.get(parts.prefix)) |def| {
                if (def.prefix and def.iri != null) {
                    try self.p.spend(0, def.iri.?.len);
                    return try self.checkLabel(try std.mem.concat(self.a, u8, &.{ def.iri.?, parts.suffix }));
                }
            }
        }
        return if (hasScheme(name)) name else null;
    }

    fn optionalString(_: QuadWriter, v: ?json.Value) Error!?[]const u8 {
        return switch (v orelse return null) {
            .null => null,
            .str => |s| s,
            else => Error.NQuadsUnsupported,
        };
    }

    /// The value of the keyword `name`. Two of them are an error.
    fn find(obj: []const json.Member, keys: []const ?Key, name: []const u8) Error!?json.Value {
        var found: ?json.Value = null;
        for (obj, keys) |member, key| {
            if (key == null or !std.mem.eql(u8, key.?.iri, name)) continue;
            if (found != null) return Error.NQuadsUnsupported;
            found = member.v;
        }
        return found;
    }

    fn allowOnly(keys: []const ?Key, names: []const []const u8) Error!void {
        for (keys) |key| if (key != null and !isOneOf(key.?.iri, names)) return Error.NQuadsUnsupported;
    }

    fn isOneOf(iri: []const u8, names: []const []const u8) bool {
        for (names) |name| if (std.mem.eql(u8, iri, name)) return true;
        return false;
    }
};

// =============================================================================
// Helper Functions
// =============================================================================

/// The two parts of `value` if it may be a compact IRI: neither `_:label` nor
/// `scheme://...`.
fn splitCompactIri(value: []const u8) ?struct { prefix: []const u8, suffix: []const u8 } {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return null;
    const prefix = value[0..colon];
    const suffix = value[colon + 1 ..];
    if (colon == 0 or std.mem.eql(u8, prefix, "_") or std.mem.startsWith(u8, suffix, "//")) return null;
    return .{ .prefix = prefix, .suffix = suffix };
}

/// The value of the first member called `name`.
fn memberValue(obj: []const json.Member, name: []const u8) ?json.Value {
    for (obj) |member| if (std.mem.eql(u8, member.k, name)) return member.v;
    return null;
}

/// The value of `@direction` in a context. Null is no direction.
fn directionOf(value: json.Value) Error!?Context.Direction {
    if (value == .null) return null;
    if (value != .str) return Error.ExpansionUnsupported;
    return std.meta.stringToEnum(Context.Direction, value.str) orelse Error.ExpansionUnsupported;
}

/// Whether `name` is an IRI or a blank node label.
fn isIriOrBlank(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "_:") or hasScheme(name);
}

/// Whether `iri` starts with a scheme.
fn hasScheme(iri: []const u8) bool {
    for (iri, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z' => {},
        '0'...'9', '+', '-', '.' => if (i == 0) return false,
        ':' => return i > 0,
        else => return false,
    };
    return false;
}

/// `reference` resolved against `base`, or null if that gives no IRI with a
/// scheme. Owned by the caller.
fn resolveIri(a: std.mem.Allocator, base: ?[]const u8, reference: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (hasScheme(reference)) return try a.dupe(u8, reference);
    const parsed_base = uri_mod.parse(base orelse return null) catch return null;
    const parsed = uri_mod.parse(reference) catch return null;
    var resolved = uri_mod.resolve(a, parsed_base, parsed) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer resolved.deinit(a);
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    // An allocating writer only fails when it is out of memory.
    resolved.format(&aw.writer) catch return error.OutOfMemory;
    if (!hasScheme(aw.written())) return null;
    return try aw.toOwnedSlice();
}

/// Whether `tag` is an N-Quads language tag without its `@`:
/// [a-zA-Z]+ ('-' [a-zA-Z0-9]+)*
fn isLanguageTag(tag: []const u8) bool {
    var parts = std.mem.splitScalar(u8, tag, '-');
    var first = true;
    while (parts.next()) |part| : (first = false) {
        if (part.len == 0) return false;
        for (part) |c| if (!(if (first) std.ascii.isAlphabetic(c) else std.ascii.isAlphanumeric(c))) return false;
    }
    return true;
}

/// Whether `iri` can stand between `<` and `>` in N-Quads (production IRIREF).
fn isIriText(iri: []const u8) bool {
    for (iri) |c| switch (c) {
        0x00...0x20, '<', '>', '"', '{', '}', '|', '^', '`', '\\' => return false,
        else => {},
    };
    return std.unicode.utf8ValidateSlice(iri);
}

/// Whether `label`, which starts with `_:`, is an N-Quads BLANK_NODE_LABEL:
/// `_:` (PN_CHARS_U | [0-9]) ((PN_CHARS | '.')* PN_CHARS)?
fn isBlankNodeLabel(label: []const u8) bool {
    const name = label["_:".len..];
    if (name.len == 0 or name[name.len - 1] == '.') return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var iter = view.iterator();
    var first = true;
    while (iter.nextCodepoint()) |cp| : (first = false) {
        const allowed = switch (cp) {
            // PN_CHARS_U and digits
            'A'...'Z', 'a'...'z', '0'...'9', '_', ':' => true,
            0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF, 0x370...0x37D, 0x37F...0x1FFF => true,
            0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF, 0x3001...0xD7FF => true,
            0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF => true,
            // the rest of PN_CHARS, and '.'
            '-', '.', 0xB7, 0x300...0x36F, 0x203F...0x2040 => !first,
            else => false,
        };
        if (!allowed) return false;
    }
    return true;
}

fn freeValue(allocator: std.mem.Allocator, value: json.Value) void {
    switch (value) {
        .null, .bool, .num => {},
        .str => |s| allocator.free(s),
        .arr => |arr| {
            for (arr) |item| {
                freeValue(allocator, item);
            }
            allocator.free(arr);
        },
        .obj => |obj| {
            for (obj) |m| {
                allocator.free(m.k);
                freeValue(allocator, m.v);
            }
            allocator.free(obj);
        },
    }
}

/// Deep-copy `value`, including the text of its numbers, into a document of its
/// own.
fn copyDocument(allocator: std.mem.Allocator, value: json.Value) (Error || std.mem.Allocator.Error)!json.Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const root = try copyIntoArena(arena.allocator(), value, 0);
    return .{ .arena = arena, .root = root };
}

fn copyIntoArena(arena: std.mem.Allocator, value: json.Value, depth: u32) (Error || std.mem.Allocator.Error)!json.Value {
    if (depth > (Options{}).max_depth) return Error.MaxDepthExceeded;
    switch (value) {
        .null, .bool => return value,
        .num => |n| return .{ .num = .{
            .lexeme = try arena.dupe(u8, n.lexeme),
            .sign = n.sign,
            .digits = try arena.dupe(u8, n.digits),
            .exp10 = n.exp10,
        } },
        .str => |s| return .{ .str = try arena.dupe(u8, s) },
        .arr => |arr| {
            const items = try arena.alloc(json.Value, arr.len);
            for (items, arr) |*to, from| to.* = try copyIntoArena(arena, from, depth + 1);
            return .{ .arr = items };
        },
        .obj => |obj| {
            const members = try arena.alloc(json.Member, obj.len);
            for (members, obj) |*to, from| to.* = .{
                .k = try arena.dupe(u8, from.k),
                .v = try copyIntoArena(arena, from.v, depth + 1),
            };
            return .{ .obj = members };
        },
    }
}

/// Depth-bounded deep clone: returns
/// `Error.MaxDepthExceeded` once `depth` exceeds `max_depth`, so cloning an
/// untrusted, deeply nested `Value` tree cannot overflow the stack. Partial
/// allocations on the error path are released so no memory leaks.
fn cloneValueDepth(
    allocator: std.mem.Allocator,
    value: json.Value,
    depth: u32,
    max_depth: u32,
) (Error || std.mem.Allocator.Error)!json.Value {
    if (depth > max_depth) return Error.MaxDepthExceeded;

    switch (value) {
        .null => return .null,
        .bool => |b| return .{ .bool = b },
        .num => |n| return .{ .num = n },
        .str => |s| return .{ .str = try allocator.dupe(u8, s) },
        .arr => |arr| {
            var result = try allocator.alloc(json.Value, arr.len);
            var filled: usize = 0;
            errdefer {
                for (result[0..filled]) |item| freeValue(allocator, item);
                allocator.free(result);
            }
            for (arr, 0..) |item, i| {
                result[i] = try cloneValueDepth(allocator, item, depth + 1, max_depth);
                filled = i + 1;
            }
            return .{ .arr = result };
        },
        .obj => |obj| {
            var result = try allocator.alloc(json.Member, obj.len);
            var filled: usize = 0;
            errdefer {
                for (result[0..filled]) |m| {
                    allocator.free(m.k);
                    freeValue(allocator, m.v);
                }
                allocator.free(result);
            }
            for (obj, 0..) |m, i| {
                const k = try allocator.dupe(u8, m.k);
                errdefer allocator.free(k);
                const v = try cloneValueDepth(allocator, m.v, depth + 1, max_depth);
                result[i] = .{ .k = k, .v = v };
                filled = i + 1;
            }
            return .{ .obj = result };
        },
    }
}

// =============================================================================
// Convenience Functions
// =============================================================================

/// Expand a JSON-LD document
pub fn expand(allocator: std.mem.Allocator, document: json.Value, options: Options) !json.Value {
    var processor = Processor.init(allocator, options);
    defer processor.deinit();
    return processor.expand(document);
}

/// Compact a JSON-LD document
pub fn compact(allocator: std.mem.Allocator, document: json.Value, context: json.Value, options: Options) !json.Value {
    var processor = Processor.init(allocator, options);
    defer processor.deinit();
    return processor.compact(document, context);
}

/// Flatten a JSON-LD document
pub fn flatten(allocator: std.mem.Allocator, document: json.Value, context: ?json.Value, options: Options) !json.Value {
    var processor = Processor.init(allocator, options);
    defer processor.deinit();
    return processor.flatten(document, context);
}

/// Frame a JSON-LD document
pub fn frame(allocator: std.mem.Allocator, document: json.Value, frame_val: json.Value, options: Options) !json.Value {
    var processor = Processor.init(allocator, options);
    defer processor.deinit();
    return processor.frame(document, frame_val);
}

/// Convert JSON-LD to N-Quads
pub fn toNQuads(allocator: std.mem.Allocator, document: json.Value, options: Options) ![]const u8 {
    var processor = Processor.init(allocator, options);
    defer processor.deinit();
    return processor.toNQuads(document);
}

// =============================================================================
// Tests
// =============================================================================

test "Keywords.isKeyword" {
    try std.testing.expect(Keywords.isKeyword("@context"));
    try std.testing.expect(Keywords.isKeyword("@id"));
    try std.testing.expect(Keywords.isKeyword("@type"));
    try std.testing.expect(!Keywords.isKeyword("name"));
    try std.testing.expect(!Keywords.isKeyword(""));
}

test "getIriType" {
    try std.testing.expectEqual(IriType.absolute, getIriType("http://example.org/"));
    try std.testing.expectEqual(IriType.compact, getIriType("ex:name"));
    try std.testing.expectEqual(IriType.blank, getIriType("_:b0"));
    try std.testing.expectEqual(IriType.keyword, getIriType("@type"));
    try std.testing.expectEqual(IriType.relative, getIriType("name"));
}

test "Context basic operations" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();

    // Add a term
    var term_def = TermDefinition.init();
    term_def.iri = try allocator.dupe(u8, "http://example.org/name");
    const key = try allocator.dupe(u8, "name");
    try ctx.terms.put(key, term_def);

    const found = ctx.getTerm("name");
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings("http://example.org/name", found.?.iri.?);
}

test "Processor expand simple" {
    const allocator = std.testing.allocator;
    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    const result = try processor.expand(.{ .str = "hello" });
    defer freeValue(allocator, result);

    try std.testing.expect(result == .str);
    try std.testing.expectEqualStrings("hello", result.str);
}

test "Processor expand with context" {
    const allocator = std.testing.allocator;
    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    // Create a document with context
    var ctx_members = [_]json.Member{
        .{ .k = "name", .v = .{ .str = "http://schema.org/name" } },
    };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .obj = &ctx_members } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    const result = try processor.expand(.{ .obj = &doc_members });
    defer freeValue(allocator, result);

    try std.testing.expect(result == .obj);
}

test "toNQuads basic" {
    // Use arena allocator to avoid tracking individual allocations
    // since expand() has complex shared memory semantics
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Use compile-time string literals which don't need freeing
    var members = [_]json.Member{
        .{ .k = "@id", .v = .{ .str = "http://example.org/person/1" } },
        .{ .k = "http://schema.org/name", .v = .{ .str = "Alice" } },
    };

    const nquads = try toNQuads(allocator, .{ .obj = &members }, .{});

    try std.testing.expect(nquads.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, nquads, "Alice") != null);
}

test "RemoteContextLoader init/deinit" {
    // Use arena allocator since contexts may reference string literals
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var loader = RemoteContextLoader.init(allocator);
    defer loader.deinit();

    // Initial stats should be zero
    const stats = loader.getCacheStats();
    try std.testing.expectEqual(@as(usize, 0), stats.hits);
    try std.testing.expectEqual(@as(usize, 0), stats.misses);
    try std.testing.expectEqual(@as(usize, 0), stats.size);
}

test "RemoteContextLoader cache operations" {
    // Use arena allocator since contexts may reference string literals
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var loader = RemoteContextLoader.init(allocator);
    // Don't defer deinit - arena handles cleanup

    // Preload a simple context (just null value to avoid string freeing issues)
    try loader.preloadContext("https://example.org/context.jsonld", .null);

    // Should be in cache
    const stats = loader.getCacheStats();
    try std.testing.expectEqual(@as(usize, 1), stats.size);

    // Load should return the cached context
    const loaded = loader.loadContext("https://example.org/context.jsonld");
    try std.testing.expect(loaded != null);
    try std.testing.expect(loaded.? == .null);

    // Should count as hit
    const stats2 = loader.getCacheStats();
    try std.testing.expectEqual(@as(usize, 1), stats2.hits);
}

test "RemoteContextLoader loadContext miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var loader = RemoteContextLoader.init(allocator);

    // Without a fetch function, load should fail
    const loaded = loader.loadContext("https://example.org/unknown.jsonld");
    try std.testing.expect(loaded == null);

    // Should count as miss
    const stats = loader.getCacheStats();
    try std.testing.expectEqual(@as(usize, 1), stats.misses);
}

test "RemoteContextLoader clearCache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var loader = RemoteContextLoader.init(allocator);

    // Preload a context (use null to avoid string issues)
    try loader.preloadContext("https://example.org/test.jsonld", .null);

    // Verify it's there
    try std.testing.expectEqual(@as(usize, 1), loader.getCacheStats().size);

    // Clear the cache
    loader.clearCache();

    // Should be empty
    try std.testing.expectEqual(@as(usize, 0), loader.getCacheStats().size);
    try std.testing.expectEqual(@as(usize, 0), loader.getCacheStats().hits);
}

// NEW-005: fetch function for the cache-eviction UAF test. The loader frees the
// returned content with its own allocator, so the content must be allocated by
// the same allocator. A bare `fn` pointer carries no allocator, so the test
// publishes one here before driving the loader.
var new005_fetch_allocator: ?std.mem.Allocator = null;
fn new005FetchFn(url: []const u8) RemoteContextLoader.FetchError![]const u8 {
    _ = url;
    const a = new005_fetch_allocator orelse return error.NetworkError;
    // Minimal valid JSON object; parsed and cached by loadContext.
    return a.dupe(u8, "{}") catch return error.NetworkError;
}

test "NEW-005: cache eviction does not use freed key (no UAF)" {
    // Leak/UAF-detecting allocator (NOT an arena): a use-after-free read of the
    // evicted key and any leak of the evicted entry are caught here.
    const allocator = std.testing.allocator;

    var loader = RemoteContextLoader.init(allocator);
    defer loader.deinit();

    // Shrink the cache so a single extra load forces an eviction.
    loader.max_cache_size = 2;
    new005_fetch_allocator = allocator;
    defer new005_fetch_allocator = null;
    loader.setFetchFunction(new005FetchFn);

    // Fill the cache to capacity. The loader copies the URL and the context.
    var ctx_a = [_]json.Member{.{ .k = "a", .v = .{ .str = "http://schema.org/a" } }};
    var ctx_b = [_]json.Member{.{ .k = "b", .v = .{ .str = "http://schema.org/b" } }};
    try loader.preloadContext("https://example.org/a.jsonld", .{ .obj = &ctx_a });
    try loader.preloadContext("https://example.org/b.jsonld", .{ .obj = &ctx_b });
    try std.testing.expectEqual(@as(usize, 2), loader.getCacheStats().size);

    // A fresh load (miss) triggers the eviction branch. Before the fix this
    // hashed/compared the just-freed key pointer -> UAF; after the fix it
    // fetchRemoves while the key is still live.
    const loaded = loader.loadContext("https://example.org/c.jsonld");
    try std.testing.expect(loaded != null);

    // Cache stayed at capacity (one evicted, one inserted).
    try std.testing.expectEqual(@as(usize, 2), loader.getCacheStats().size);
}

// =============================================================================
// JSON-LD Edge Case Tests
// =============================================================================

test "getIriType edge cases" {
    // Empty string
    try std.testing.expectEqual(IriType.relative, getIriType(""));

    // Single colon - treated as relative (empty prefix)
    try std.testing.expectEqual(IriType.relative, getIriType(":"));

    // Blank node
    try std.testing.expectEqual(IriType.blank, getIriType("_:b0"));
    try std.testing.expectEqual(IriType.blank, getIriType("_:"));

    // HTTP vs HTTPS
    try std.testing.expectEqual(IriType.absolute, getIriType("http://example.org"));
    try std.testing.expectEqual(IriType.absolute, getIriType("https://example.org"));

    // URN - treated as compact IRI (urn is the prefix)
    try std.testing.expectEqual(IriType.compact, getIriType("urn:isbn:123"));

    // Compact IRI
    try std.testing.expectEqual(IriType.compact, getIriType("schema:name"));
    try std.testing.expectEqual(IriType.compact, getIriType("foaf:Person"));
}

test "Keywords.isKeyword edge cases" {
    // All standard keywords
    try std.testing.expect(Keywords.isKeyword("@context"));
    try std.testing.expect(Keywords.isKeyword("@id"));
    try std.testing.expect(Keywords.isKeyword("@type"));
    try std.testing.expect(Keywords.isKeyword("@value"));
    try std.testing.expect(Keywords.isKeyword("@graph"));
    try std.testing.expect(Keywords.isKeyword("@list"));
    try std.testing.expect(Keywords.isKeyword("@set"));
    try std.testing.expect(Keywords.isKeyword("@language"));

    // isKeyword returns true for anything starting with @
    try std.testing.expect(Keywords.isKeyword("@custom"));
    try std.testing.expect(!Keywords.isKeyword("context")); // No @
    try std.testing.expect(!Keywords.isKeyword("")); // Empty
    try std.testing.expect(Keywords.isKeyword("@")); // Just @ is still a keyword pattern
}

test "Context term lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ctx = Context.init(allocator);

    // Add a term
    const def = TermDefinition{
        .iri = try allocator.dupe(u8, "http://schema.org/name"),
        .prefix = false,
        .type_mapping = null,
        .language = null,
        .direction = null,
        .container = .none,
        .nest = null,
        .index = null,
        .local_context = null,
        .protected = false,
        .reverse = false,
    };
    try ctx.terms.put(try allocator.dupe(u8, "name"), def);

    // Lookup existing term
    const found = ctx.terms.get("name");
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings("http://schema.org/name", found.?.iri.?);

    // Lookup non-existent term
    const not_found = ctx.terms.get("unknown");
    try std.testing.expect(not_found == null);
}

test "Processor expand empty object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var processor = Processor.init(allocator, .{});
    var empty_members = [_]json.Member{};
    const result = try processor.expand(.{ .obj = &empty_members });

    try std.testing.expect(result == .obj);
    try std.testing.expectEqual(@as(usize, 0), result.obj.len);
}

test "Processor expand array of values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var processor = Processor.init(allocator, .{});
    var values = [_]json.Value{ .null, .{ .bool = true }, .{ .bool = false } };
    const result = try processor.expand(.{ .arr = &values });

    try std.testing.expect(result == .arr);
}

// =============================================================================
// DoS / correctness regression tests (ASR-009, ASR-023, GAP-009, GAP-010)
// =============================================================================

/// Build a `depth`-deep nested single-element array tree: [[[...value...]]].
/// Allocated from `allocator` (use an arena in tests for easy cleanup).
fn buildDeepArray(allocator: std.mem.Allocator, depth: usize, leaf: json.Value) !json.Value {
    var current = leaf;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        const arr = try allocator.alloc(json.Value, 1);
        arr[0] = current;
        current = .{ .arr = arr };
    }
    return current;
}

test "ASR-009: deeply nested array expand returns MaxDepthExceeded (no crash)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Tree far deeper than the default max_depth (256).
    const deep = try buildDeepArray(allocator, 5000, .{ .str = "leaf" });

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    try std.testing.expectError(Error.MaxDepthExceeded, processor.expand(deep));
}

test "ASR-009: max_depth is configurable and bounds expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // 20-deep tree. With a generous cap it expands; with a tiny cap it fails.
    const deep = try buildDeepArray(allocator, 20, .{ .str = "leaf" });

    {
        var processor = Processor.init(allocator, .{ .max_depth = 1000 });
        defer processor.deinit();
        const ok = try processor.expand(deep);
        try std.testing.expect(ok == .arr);
    }
    {
        var processor = Processor.init(allocator, .{ .max_depth = 4 });
        defer processor.deinit();
        try std.testing.expectError(Error.MaxDepthExceeded, processor.expand(deep));
    }
}

test "ASR-009: deeply nested frame input returns MaxDepthExceeded (no crash)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const deep = try buildDeepArray(allocator, 5000, .{ .str = "leaf" });

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    // Frame expands the document first, so the depth guard trips during expand.
    var frame_members = [_]json.Member{};
    try std.testing.expectError(
        Error.MaxDepthExceeded,
        processor.frame(deep, .{ .obj = &frame_members }),
    );
}

// Test document loader that always returns the SAME url it was asked for as a
// string context, producing a self-referential context resolution cycle.
var self_reference = [_]json.Member{.{ .k = "@context", .v = .null }};

fn selfReferentialLoader(url: []const u8) ?json.Value {
    self_reference[0].v = .{ .str = url };
    return .{ .obj = &self_reference };
}

test "ASR-009: self-referential @context returns RecursiveContext (no infinite loop)" {
    // Use the leak-detecting testing allocator (no arena): this also verifies
    // the cycle-guard cleanup path (resolving_contexts key dup/remove) and the
    // error unwind leak nothing.
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{
        .document_loader = selfReferentialLoader,
    });
    defer processor.deinit();

    // Document whose @context is a URL the loader resolves back to itself.
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .str = "https://example.org/ctx.jsonld" } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    try std.testing.expectError(
        Error.RecursiveContext,
        processor.expand(.{ .obj = &doc_members }),
    );
}

test "GAP-010: URL @context with no document loader returns ContextNotLoaded" {
    // Leak-detecting allocator: error path must free everything it allocated.
    const allocator = std.testing.allocator;

    // No document_loader configured.
    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .str = "https://example.org/ctx.jsonld" } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    try std.testing.expectError(
        Error.ContextNotLoaded,
        processor.expand(.{ .obj = &doc_members }),
    );
}

// Loader that returns a real object context for a known import URL.
// Backed by static storage so it owns no heap memory (matches how the real
// `document_loader` contract works: the loader owns the returned value).
var import_ctx_members = [_]json.Member{
    .{ .k = "name", .v = .{ .str = "http://schema.org/name" } },
};
var import_document = [_]json.Member{.{ .k = "@context", .v = .{ .obj = &import_ctx_members } }};

fn importLoader(url: []const u8) ?json.Value {
    if (std.mem.eql(u8, url, "https://example.org/base.jsonld")) {
        return .{ .obj = &import_document };
    }
    return null;
}

test "GAP-009: @import is resolved and merged (not silently dropped)" {
    // Use the leak-detecting testing allocator (no arena): the previous arena
    // masked any per-allocation leak in the @import context merge/move path
    // (createTermDefinition, processContext merge). Running raw guards those
    // move/merge semantics -- every duped key/value must be owned and freed.
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{
        .document_loader = importLoader,
    });
    defer processor.deinit();

    // @context that imports another context and adds nothing else.
    var ctx_members = [_]json.Member{
        .{ .k = "@import", .v = .{ .str = "https://example.org/base.jsonld" } },
    };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .obj = &ctx_members } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    const result = try processor.expand(.{ .obj = &doc_members });
    defer freeValue(allocator, result);

    // The imported context defines `name` -> http://schema.org/name, so the
    // expanded object must contain that IRI as a key (proving @import merged).
    try std.testing.expect(result == .obj);
    var found = false;
    for (result.obj) |m| {
        if (std.mem.eql(u8, m.k, "http://schema.org/name")) found = true;
    }
    try std.testing.expect(found);
}

test "GAP-009: @import with no loader returns ContextImportFailed (not dropped)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // No loader configured: @import cannot be resolved and must error rather
    // than be silently skipped.
    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    var ctx_members = [_]json.Member{
        .{ .k = "@import", .v = .{ .str = "https://example.org/base.jsonld" } },
    };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .obj = &ctx_members } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    try std.testing.expectError(
        Error.ContextImportFailed,
        processor.expand(.{ .obj = &doc_members }),
    );
}

test "NEW-004: array @context expansion does not leak a Context per call" {
    // Leak-detecting allocator (NOT an arena): before the fix the `.arr` branch
    // of processContext orphaned its seed clone every call (the `if (i > 0)`
    // guard skipped freeing iteration 0's seed), leaking one Context. This must
    // be clean now.
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    // Array @context with two object entries -> two loop iterations, each
    // superseding the prior live context. All seeds must be freed exactly once.
    var ctx0 = [_]json.Member{.{ .k = "name", .v = .{ .str = "http://schema.org/name" } }};
    var ctx1 = [_]json.Member{.{ .k = "age", .v = .{ .str = "http://schema.org/age" } }};
    var ctx_arr = [_]json.Value{ .{ .obj = &ctx0 }, .{ .obj = &ctx1 } };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .arr = &ctx_arr } },
        .{ .k = "name", .v = .{ .str = "x" } },
    };

    const result = try processor.expand(.{ .obj = &doc_members });
    defer freeValue(allocator, result);

    // The array context defines `name` -> http://schema.org/name, so expansion
    // must rename the `name` key to that IRI (proves the array was applied).
    try std.testing.expect(result == .obj);
    var found = false;
    for (result.obj) |m| {
        if (std.mem.eql(u8, m.k, "http://schema.org/name")) found = true;
    }
    try std.testing.expect(found);
}

test "NEW-004: single-object @context control is leak-free" {
    // Control: a single-object @context never hit the `.arr` seed-orphan bug;
    // this guards against a regression in the shared clone/free ownership.
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    var ctx_members = [_]json.Member{.{ .k = "name", .v = .{ .str = "http://schema.org/name" } }};
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .obj = &ctx_members } },
        .{ .k = "name", .v = .{ .str = "x" } },
    };

    const result = try processor.expand(.{ .obj = &doc_members });
    defer freeValue(allocator, result);
    try std.testing.expect(result == .obj);
}

test "NEW-004: string/URL @context expansion does not leak the seed clone" {
    // Leak-detecting allocator: the `.str` branch returned the recursive call's
    // result while orphaning its seed clone `result`. With a loader configured,
    // a URL-valued @context must expand cleanly with no leak.
    const allocator = std.testing.allocator;

    // `importLoader` resolves https://example.org/base.jsonld -> object context
    // {name -> http://schema.org/name} (defined above for the GAP-009 tests).
    var processor = Processor.init(allocator, .{
        .document_loader = importLoader,
    });
    defer processor.deinit();

    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .str = "https://example.org/base.jsonld" } },
        .{ .k = "name", .v = .{ .str = "x" } },
    };

    const result = try processor.expand(.{ .obj = &doc_members });
    defer freeValue(allocator, result);

    try std.testing.expect(result == .obj);
    var found = false;
    for (result.obj) |m| {
        if (std.mem.eql(u8, m.k, "http://schema.org/name")) found = true;
    }
    try std.testing.expect(found);
}

test "NEW-004: array @context error path frees live context without double-free" {
    // A two-element array @context where the SECOND entry is an unresolvable
    // URL-valued context (no loader) forces an error AFTER the first iteration
    // already freed the seed in-loop. The function-level errdefer must free only
    // the still-live context (the one produced by iteration 0), not the freed
    // seed -- proving no double-free and no leak on the error unwind.
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{}); // no document_loader
    defer processor.deinit();

    var ctx0 = [_]json.Member{.{ .k = "name", .v = .{ .str = "http://schema.org/name" } }};
    var ctx_arr = [_]json.Value{
        .{ .obj = &ctx0 },
        .{ .str = "https://example.org/missing.jsonld" }, // unresolvable -> error
    };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .arr = &ctx_arr } },
        .{ .k = "name", .v = .{ .str = "x" } },
    };

    try std.testing.expectError(
        Error.ContextNotLoaded,
        processor.expand(.{ .obj = &doc_members }),
    );
}

test "ASR-023: blank node ids are per-instance and deterministic across runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Two independent processor instances must produce identical blank-node
    // numbering, i.e. both start their counter at 0 (no shared global state /
    // no continuously-incrementing module-global counter).
    var p1 = Processor.init(allocator, .{});
    defer p1.deinit();
    const id1a = try p1.generateBlankNodeId();
    const id1b = try p1.generateBlankNodeId();

    var p2 = Processor.init(allocator, .{});
    defer p2.deinit();
    const id2a = try p2.generateBlankNodeId();
    const id2b = try p2.generateBlankNodeId();

    // Each fresh instance restarts numbering deterministically.
    try std.testing.expectEqualStrings("_:b0", id1a);
    try std.testing.expectEqualStrings("_:b1", id1b);
    try std.testing.expectEqualStrings("_:b0", id2a);
    try std.testing.expectEqualStrings("_:b1", id2b);
}

// =============================================================================
// NASR-002: depth-limit error path must not leak partial work
//
// These build a deeply nested caller-owned `Value` tree with the leak-detecting
// testing allocator (and free it themselves), then feed it to a Processor that
// ALSO uses the testing allocator. The depth guard trips mid-build, so the
// processor's recursive builders accumulate a partial prefix of duped keys and
// expanded child subtrees before unwinding. The testing allocator fails the
// test if that partial work is not freed on the error path.
// =============================================================================

/// Build a `depth`-deep nested single-member object tree, all strings duped
/// from `allocator` so each level owns real heap key/value allocations:
///   {"http://n/k": {"http://n/k": ... "leaf-value" ...}}
/// Free with `freeValue(allocator, ...)`.
fn buildDeepObject(allocator: std.mem.Allocator, depth: usize) !json.Value {
    var current: json.Value = .{ .str = try allocator.dupe(u8, "leaf-value") };
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        const members = try allocator.alloc(json.Member, 1);
        members[0] = .{
            .k = try allocator.dupe(u8, "http://n/k"),
            .v = current,
        };
        current = .{ .obj = members };
    }
    return current;
}

test "NASR-002: deep object expand error path frees partial work (no leak)" {
    // No arena: testing.allocator detects any leak in the processor's internal
    // partial expansion when MaxDepthExceeded unwinds.
    const allocator = std.testing.allocator;

    const deep = try buildDeepObject(allocator, 600);
    defer freeValue(allocator, deep);

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    try std.testing.expectError(Error.MaxDepthExceeded, processor.expand(deep));
}

test "NASR-002: deep array expand error path frees partial work (no leak)" {
    const allocator = std.testing.allocator;

    // Each array level wraps an object so expandInternal's .arr branch
    // accumulates already-expanded object subtrees before tripping the guard.
    const inner = try buildDeepObject(allocator, 1);
    const deep = try buildDeepArray(allocator, 600, inner);
    defer freeValue(allocator, deep);

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    try std.testing.expectError(Error.MaxDepthExceeded, processor.expand(deep));
}

test "NASR-002: deep object compact error path frees partial work (no leak)" {
    const allocator = std.testing.allocator;

    const deep = try buildDeepObject(allocator, 600);
    defer freeValue(allocator, deep);

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    // An empty object context: compact must expand first (which trips the guard)
    // OR reach compactInternal; either way no partial work may leak.
    var ctx_members = [_]json.Member{};
    try std.testing.expectError(
        Error.MaxDepthExceeded,
        processor.compact(deep, .{ .obj = &ctx_members }),
    );
}

test "NASR-002: deep object frame error path frees partial work (no leak)" {
    const allocator = std.testing.allocator;

    const deep = try buildDeepObject(allocator, 600);
    defer freeValue(allocator, deep);

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    var frame_members = [_]json.Member{};
    try std.testing.expectError(
        Error.MaxDepthExceeded,
        processor.frame(deep, .{ .obj = &frame_members }),
    );
}

// =============================================================================
// NQUAL-007: a non-string @import must not be silently dropped
// =============================================================================

test "NQUAL-007: non-string @import returns ContextImportFailed (not dropped)" {
    const allocator = std.testing.allocator;

    var processor = Processor.init(allocator, .{});
    defer processor.deinit();

    // @import set to a non-string (here an object) rather than a string IRI.
    // This must error rather than silently `continue` past the import.
    var import_obj = [_]json.Member{};
    var ctx_members = [_]json.Member{
        .{ .k = "@import", .v = .{ .obj = &import_obj } },
    };
    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .obj = &ctx_members } },
        .{ .k = "name", .v = .{ .str = "Alice" } },
    };

    try std.testing.expectError(
        Error.ContextImportFailed,
        processor.expand(.{ .obj = &doc_members }),
    );
}

// =============================================================================
// NASR/OOM: createTermDefinition partial-build leak guard
//
// `createTermDefinition` dupes @id/@type/@language into a TermDefinition
// incrementally, then dupes a key and inserts into the term map. Before the
// errdefer fix, an allocation failure partway through leaked the already-duped
// fields (and a failed map insert leaked the key). This test sweeps the
// allocation fail index with std.testing.FailingAllocator over the
// leak-detecting testing allocator: at every failure point the partial work
// must be fully freed, so the testing allocator reports no leak.
// =============================================================================

test "NASR/OOM: createTermDefinition frees partial work on allocation failure (no leak)" {
    var saw_oom = false;
    var fail_index: usize = 0;
    // The full-object path dupes @id, @type, @language, then the key, then
    // inserts (the map's first put also allocates its backing store), so a small
    // sweep covers every allocation in the build.
    while (fail_index < 24) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        const fa = failing.allocator();

        // Processor/Context init perform no allocation until first map insert,
        // so they are safe to build directly on the failing allocator.
        var processor = Processor.init(fa, .{});
        defer processor.deinit();

        var context = Context.init(fa);
        defer context.deinit();

        // A full @id/@type/@language object definition exercises every
        // incremental dupe in the build path.
        var def_members = [_]json.Member{
            .{ .k = Keywords.id, .v = .{ .str = "http://example.org/term" } },
            .{ .k = Keywords.type_kw, .v = .{ .str = "@id" } },
            .{ .k = Keywords.language, .v = .{ .str = "en" } },
        };

        const res = processor.createTermDefinition(&context, &context, "myTerm", .{ .obj = &def_members }, false, null, 0);
        if (res) |_| {
            // Build completed before the fail index: term owned by `context`,
            // freed by context.deinit(). Nothing else to do.
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            // On the error path the partial fields must already be freed by the
            // errdefer; context holds no term for "myTerm". The testing allocator
            // (backing `failing`) will fail this test at teardown if anything
            // duped before the failure leaked.
        }
    }
    // Prove the sweep actually exercised at least one OOM unwind.
    try std.testing.expect(saw_oom);
}

// =============================================================================
// SONNY-8483: ownership of remote contexts
// =============================================================================

/// Allocator for the fetch functions below; the loader frees what they return
/// with its own allocator, and a plain `fn` pointer cannot carry one.
var fetch_allocator: std.mem.Allocator = std.testing.allocator;

/// Fetch function that serves `{"term":"<url>#term","version":1.1}`.
fn fetchTermContext(url: []const u8) RemoteContextLoader.FetchError![]const u8 {
    return std.fmt.allocPrint(fetch_allocator, "{{\"term\":\"{s}#term\",\"version\":1.1}}", .{url}) catch
        return error.NetworkError;
}

fn expectTermContext(context: json.Value, url: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 2), context.obj.len);
    try std.testing.expectEqualStrings("term", context.obj[0].k);
    try std.testing.expect(std.mem.startsWith(u8, context.obj[0].v.str, url));
    try std.testing.expectEqualStrings("#term", context.obj[0].v.str[url.len..]);
    try std.testing.expectEqualStrings("1.1", context.obj[1].v.num.lexeme);
}

test "SONNY-8483: a fetched, non-empty context is freed as a whole" {
    var loader = RemoteContextLoader.init(std.testing.allocator);
    defer loader.deinit();
    loader.max_cache_size = 2;
    loader.setFetchFunction(fetchTermContext);

    // Fill the cache, evict, clear, and leave an entry for deinit.
    for ([_][]const u8{ "https://a", "https://b", "https://c", "https://c" }) |url| {
        try expectTermContext(loader.loadContext(url).?, url);
    }
    try std.testing.expectEqual(@as(usize, 2), loader.getCacheStats().size);
    try std.testing.expectEqual(@as(usize, 1), loader.getCacheStats().hits);
    loader.clearCache();
    try std.testing.expectEqual(@as(usize, 0), loader.getCacheStats().size);
    try expectTermContext(loader.loadContext("https://d").?, "https://d");
}

test "SONNY-8483: a preloaded context is a copy" {
    const allocator = std.testing.allocator;
    var loader = RemoteContextLoader.init(allocator);
    defer loader.deinit();

    // A parsed document, which its owner frees; and preloading a URL again.
    for (0..2) |_| {
        const text = try fetchTermContext("https://p");
        defer allocator.free(text);
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, text, .{}, &err);
        defer doc.deinit();
        try loader.preloadContext("https://p", doc.root);
    }
    try std.testing.expectEqual(@as(usize, 1), loader.getCacheStats().size);
    try expectTermContext(loader.loadContext("https://p").?, "https://p");
}

fn loadAndPreload(allocator: std.mem.Allocator) !void {
    fetch_allocator = allocator;
    defer fetch_allocator = std.testing.allocator;
    var loader = RemoteContextLoader.init(allocator);
    defer loader.deinit();
    loader.max_cache_size = 1;
    loader.setFetchFunction(fetchTermContext);
    var members = [_]json.Member{.{ .k = "a", .v = .{ .str = "http://a" } }};
    try loader.preloadContext("https://p", .{ .obj = &members });
    // `loadContext` reports every failure as null.
    _ = loader.loadContext("https://a") orelse return error.OutOfMemory;
    _ = loader.loadContext("https://b") orelse return error.OutOfMemory;
}

test "SONNY-8483: remote context cache is leak-clean under OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loadAndPreload, .{});
}

var array_loader: ?*RemoteContextLoader = null;

fn loadFromArrayLoader(url: []const u8) ?json.Value {
    return array_loader.?.loadContext(url);
}

/// `https://array` is an array of 120 context URLs; every other URL is a
/// context with one term.
fn fetchArrayContext(url: []const u8) RemoteContextLoader.FetchError![]const u8 {
    if (!std.mem.eql(u8, url, "https://array")) {
        return std.fmt.allocPrint(fetch_allocator, "{{\"@context\":{{\"term\":\"{s}#term\"}}}}", .{url}) catch
            return error.NetworkError;
    }
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(fetch_allocator);
    for (0..120) |i| {
        text.print(fetch_allocator, "{s}\"https://ctx/{d}\"", .{ if (i == 0) "{\"@context\":[" else ",", i }) catch
            return error.NetworkError;
    }
    text.appendSlice(fetch_allocator, "]}") catch return error.NetworkError;
    return text.toOwnedSlice(fetch_allocator) catch return error.NetworkError;
}

test "SONNY-8483: a loaded context outlives its cache entry" {
    var loader = RemoteContextLoader.init(std.testing.allocator);
    defer loader.deinit();
    loader.max_cache_size = 1;
    loader.setFetchFunction(fetchTermContext);

    const first = loader.loadContext("https://first").?;
    _ = loader.loadContext("https://second").?;
    try std.testing.expectEqual(@as(usize, 1), loader.getCacheStats().size);
    try expectTermContext(first, "https://first");

    // Replacing an entry does not invalidate the old context either.
    const second = loader.loadContext("https://second").?;
    try loader.preloadContext("https://second", .null);
    try expectTermContext(second, "https://second");

    loader.releaseEvicted();
    try std.testing.expectEqual(@as(usize, 0), loader.evicted.items.len);
    try std.testing.expect(loader.loadContext("https://second").? == .null);
}

test "SONNY-8483: a remote array of contexts larger than the cache" {
    const allocator = std.testing.allocator;
    var loader = RemoteContextLoader.init(allocator);
    defer loader.deinit();
    loader.max_cache_size = 1; // the first element evicts the array
    loader.setFetchFunction(fetchArrayContext);
    array_loader = &loader;
    defer array_loader = null;

    var doc_members = [_]json.Member{
        .{ .k = "@context", .v = .{ .str = "https://array" } },
        .{ .k = "http://other", .v = .{ .str = "x" } },
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = try expand(arena.allocator(), .{ .obj = &doc_members }, .{ .document_loader = loadFromArrayLoader });
    try std.testing.expectEqual(@as(usize, 1), result.obj.len);
    try std.testing.expectEqual(@as(usize, 121), loader.getCacheStats().misses);
}

// =============================================================================
// SONNY-8483: N-Quads output
// =============================================================================

/// Parse `text`, convert it and compare; a null `want` means any output.
fn expectNQuads(text: []const u8, want: ?[]const u8) !void {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, text, .{}, &err);
    defer doc.deinit();
    const got = try toNQuads(allocator, doc.root, .{});
    defer allocator.free(got);
    if (want) |w| try std.testing.expectEqualStrings(w, got);
}

test "SONNY-8483: an identifier cannot add quads" {
    const invalid_iris = [_][]const u8{
        \\{"@id":"http://a> <http://p> <http://o> .\n<http://evil","http://p":"x"}
        ,
        \\{"@id":"http://a","http://p> <http://o> .\n<http://evil> <http://q":"x"}
        ,
        \\{"@id":"http://a","http://p":{"@id":"http://o> .\n<http://evil> <http://q> <http://r"}}
        ,
        \\{"@id":"http://a","http://p":[{"@id":"http://a b"}]}
        ,
        \\{"@id":"http://a\\u003e","http://p":"x"}
        ,
    };
    for (invalid_iris) |text| {
        std.testing.expectError(Error.InvalidIri, expectNQuads(text, null)) catch |e| {
            std.debug.print("document: {s}\n", .{text});
            return e;
        };
    }
    const invalid_labels = [_][]const u8{
        \\{"@id":"_:b0 <http://p> <http://o> .\n_:b1","http://p":"x"}
        ,
        \\{"@id":"http://a","http://p":{"@id":"_:b0 .\n<http://evil> <http://q> _:b1"}}
        ,
        \\{"@id":"_:","http://p":"x"}
        ,
        \\{"@id":"_:-a","http://p":"x"}
        ,
        \\{"@id":"_:a.","http://p":"x"}
        ,
    };
    for (invalid_labels) |text| {
        std.testing.expectError(Error.InvalidBlankNodeLabel, expectNQuads(text, null)) catch |e| {
            std.debug.print("document: {s}\n", .{text});
            return e;
        };
    }
}

test "SONNY-8483: N-Quads literals are escaped" {
    try expectNQuads(
        \\{"@id":"http://a","http://p":"\" .\n\r\t\b\f\\\u0000\u001f\u007fé"}
    ,
        \\<http://a> <http://p> "\" .\n\r\t\b\f\\\u0000\u001F\u007Fé" .
        \\
    );
    // A number built by a caller is not limited to number characters.
    const allocator = std.testing.allocator;
    var members = [_]json.Member{
        .{ .k = "@id", .v = .{ .str = "http://a" } },
        .{ .k = "http://p", .v = .{ .num = .{ .lexeme = "1\" .\n", .sign = 1, .digits = "1", .exp10 = 0 } } },
    };
    const got = try toNQuads(allocator, .{ .obj = &members }, .{});
    defer allocator.free(got);
    try std.testing.expectEqualStrings(
        \\<http://a> <http://p> "1"^^<http://www.w3.org/2001/XMLSchema#integer> .
        \\
    , got);
    members[1].v.num.digits = "1\" .\n";
    try std.testing.expectError(Error.NQuadsUnsupported, toNQuads(allocator, .{ .obj = &members }, .{}));
}

test "SONNY-8483: distinct nodes get distinct blank node labels" {
    // The document already uses _:b1, which must not be minted.
    try expectNQuads(
        \\[{"http://p":"1"},{"http://p":"2"},{"@id":"_:b1","http://p":"3"}]
    ,
        \\_:b0 <http://p> "1" .
        \\_:b2 <http://p> "2" .
        \\_:b1 <http://p> "3" .
        \\
    );
}

test "SONNY-8483: arrays and nested nodes give well-formed quads" {
    try expectNQuads(
        \\{"@id":"http://a","http://p":["1",{"@value":true},{"http://q":2},{"@id":"http://b","http://q":2.5}]}
    ,
        \\<http://a> <http://p> "1" .
        \\<http://a> <http://p> "true"^^<http://www.w3.org/2001/XMLSchema#boolean> .
        \\<http://a> <http://p> _:b0 .
        \\_:b0 <http://q> "2"^^<http://www.w3.org/2001/XMLSchema#integer> .
        \\<http://a> <http://p> <http://b> .
        \\<http://b> <http://q> "2.5E0"^^<http://www.w3.org/2001/XMLSchema#double> .
        \\
    );
}

// =============================================================================
// SONNY-8483: memory of contexts and flattening
// =============================================================================

test "SONNY-8483: replacing or resetting a context frees the old one" {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator,
        \\{"@context":[
        \\  {"@base":"http://b","@vocab":"http://v/","@language":"en","t":"http://t/1"},
        \\  {"@base":"http://c","@vocab":"http://w/","@language":"de","t":{"@id":"http://t/2","@type":"@id"}},
        \\  null,
        \\  {"t":"http://t/3"}],
        \\ "t":"x","u":"y"}
    , .{}, &err);
    defer doc.deinit();
    const result = try expand(allocator, doc.root, .{});
    defer freeValue(allocator, result);
    try std.testing.expectEqualStrings("http://t/3", result.obj[0].k);
    // Without a vocabulary, `u` has no meaning.
    try std.testing.expectEqual(1, result.obj.len);
}

/// The node with this `@id` in `flattened`, or the only one without.
fn findNode(flattened: json.Value, id: ?[]const u8) ?[]const json.Member {
    for (flattened.obj[0].v.arr) |node| {
        const found = for (node.obj) |member| {
            if (std.mem.eql(u8, member.k, Keywords.id)) break member.v.str;
        } else null;
        if (id == null and found == null) return node.obj;
        if (id != null and found != null and std.mem.eql(u8, id.?, found.?)) return node.obj;
    }
    return null;
}

test "SONNY-8483: flatten merges a repeated node and frees generated labels" {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator,
        \\[{"@id":"http://a","http://p":"1","http://q":["1","2"]},
        \\ {"@id":"http://a","http://p":"1","http://q":"3","http://r":true},
        \\ {"@id":"_:b0","http://p":"named"},
        \\ {"http://p":"unnamed"}]
    , .{}, &err);
    defer doc.deinit();
    const result = try flatten(allocator, doc.root, null, .{});
    defer freeValue(allocator, result);

    try std.testing.expectEqual(@as(usize, 3), result.obj[0].v.arr.len);
    const merged = findNode(result, "http://a").?;
    try std.testing.expectEqual(@as(usize, 4), merged.len);
    try std.testing.expectEqualStrings("1", merged[1].v.str);
    try std.testing.expectEqual(@as(usize, 3), merged[2].v.arr.len);
    try std.testing.expectEqualStrings("3", merged[2].v.arr[2].str);
    try std.testing.expectEqual(true, merged[3].v.bool);
    // The generated label does not collide with the document's `_:b0`.
    try std.testing.expectEqualStrings("named", findNode(result, "_:b0").?[1].v.str);
    try std.testing.expectEqualStrings("unnamed", findNode(result, null).?[0].v.str);
}

fn runEveryOperation(allocator: std.mem.Allocator, document: json.Value, context: json.Value) !void {
    freeValue(allocator, try expand(allocator, document, .{}));
    freeValue(allocator, try compact(allocator, document, context, .{}));
    freeValue(allocator, try flatten(allocator, document, null, .{}));
    freeValue(allocator, try flatten(allocator, document, context, .{}));
    freeValue(allocator, try frame(allocator, document, document, .{}));
    allocator.free(try toNQuads(allocator, document, .{}));
}

test "SONNY-8483: JSON-LD processing is leak-clean under OOM" {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var context = try json.parse(allocator,
        \\[{"@base":"http://b","@vocab":"http://v/","@language":"en","t":{"@id":"http://t/1","@type":"@id","@language":"en"}},
        \\ {"@base":"http://c","@vocab":"http://w/","@language":"de","t":"http://t/2"}]
    , .{}, &err);
    defer context.deinit();
    var doc = try json.parse(allocator,
        \\[{"@id":"http://a","http://p":"1","http://q":[{"http://p":"n"},"2"]},
        \\ {"@id":"http://a","http://q":"3","http://r":true}]
    , .{}, &err);
    defer doc.deinit();
    // Expand with the context as well.
    var members = [_]json.Member{ .{ .k = "@context", .v = context.root }, .{ .k = "t", .v = doc.root } };

    try std.testing.checkAllAllocationFailures(
        allocator,
        runEveryOperation,
        .{ json.Value{ .obj = &members }, context.root },
    );
}

// =============================================================================
// SONNY-8483: processing budget
// =============================================================================

/// `{"@context":{"t0":"http://t/0",...},"http://list":[{"@context":{}},...]}`
fn nestedContextDocument(a: std.mem.Allocator, terms: usize, nested: usize) !json.Value {
    const context = try a.alloc(json.Member, terms);
    for (context, 0..) |*member, i| member.* = .{
        .k = try std.fmt.allocPrint(a, "t{d}", .{i}),
        .v = .{ .str = try std.fmt.allocPrint(a, "http://t/{d}", .{i}) },
    };
    const inner = try a.alloc(json.Member, 1);
    inner[0] = .{ .k = "@context", .v = .{ .obj = &.{} } };
    const list = try a.alloc(json.Value, nested);
    @memset(list, .{ .obj = inner });
    const members = try a.alloc(json.Member, 2);
    members[0] = .{ .k = "@context", .v = .{ .obj = context } };
    members[1] = .{ .k = "http://list", .v = .{ .arr = list } };
    return .{ .obj = members };
}

test "SONNY-8483: nested contexts share one processing budget" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // 200 contexts that each copy 100 terms: more than 20 000 operations.
    const document = try nestedContextDocument(arena.allocator(), 100, 200);
    try std.testing.expectError(
        Error.ProcessingLimitExceeded,
        expand(allocator, document, .{ .max_operations = 20_000 }),
    );

    // The budget is per call: a processor can handle the document repeatedly.
    var processor = Processor.init(allocator, .{ .max_operations = 100_000 });
    defer processor.deinit();
    for (0..5) |_| freeValue(allocator, try processor.expand(document));

    try std.testing.expectEqual(@as(u64, 5_000_000), (Options{}).max_operations);
}

var doubling_loads: usize = 0;
var doubling_names: [40][16]u8 = undefined;
var doubling_arrays: [40][2]json.Value = undefined;
var doubling_documents: [40][1]json.Member = undefined;

/// `n:<i>` is an array that names `n:<i+1>` twice; `n:39` is an empty object.
fn doublingLoader(url: []const u8) ?json.Value {
    doubling_loads += 1;
    const i = std.fmt.parseInt(usize, url["n:".len..], 10) catch return null;
    doubling_documents[i] = .{.{ .k = "@context", .v = .{ .obj = &.{} } }};
    if (i + 1 >= doubling_arrays.len) return .{ .obj = &doubling_documents[i] };
    const name = std.fmt.bufPrint(&doubling_names[i], "n:{d}", .{i + 1}) catch return null;
    doubling_arrays[i] = .{ .{ .str = name }, .{ .str = name } };
    doubling_documents[i][0].v = .{ .arr = &doubling_arrays[i] };
    return .{ .obj = &doubling_documents[i] };
}

test "SONNY-8483: remote contexts count towards the processing budget" {
    doubling_loads = 0;
    var members = [_]json.Member{.{ .k = "@context", .v = .{ .str = "n:0" } }};
    // 2^39 loads without a budget; no context is entered recursively.
    try std.testing.expectError(
        Error.ProcessingLimitExceeded,
        expand(std.testing.allocator, .{ .obj = &members }, .{
            .document_loader = doublingLoader,
            .max_operations = 1_000_000,
        }),
    );
    try std.testing.expect(doubling_loads <= 1000);
}

test "SONNY-8483: repeated long text counts towards the processing budget" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every key would be expanded to the 1 MiB vocabulary plus itself.
    const vocab = try a.alloc(u8, 1024 * 1024);
    @memset(vocab, 'v');
    var context = [_]json.Member{.{ .k = "@vocab", .v = .{ .str = vocab } }};
    const members = try a.alloc(json.Member, 1001);
    for (members[1..], 0..) |*member, i| member.* = .{
        .k = try std.fmt.allocPrint(a, "k{d}", .{i}),
        .v = .{ .bool = true },
    };
    members[0] = .{ .k = "@context", .v = .{ .obj = &context } };
    try std.testing.expectError(Error.ProcessingLimitExceeded, expand(allocator, .{ .obj = members }, .{ .max_operations = 1_000_000 }));
}

// =============================================================================
// SONNY-8483: protected terms
// =============================================================================

/// Imported by the tests below: protects every term it defines.
var protected_import = [_]json.Member{
    .{ .k = "@protected", .v = .{ .bool = true } },
    .{ .k = "a", .v = .{ .str = "http://a" } },
    .{ .k = "b", .v = .{ .str = "http://b" } },
};

var protected_document = [_]json.Member{.{ .k = "@context", .v = .{ .obj = &protected_import } }};

fn protectedLoader(url: []const u8) ?json.Value {
    return if (std.mem.eql(u8, url, "https://protected")) .{ .obj = &protected_document } else null;
}

/// Expand `{"@context": <contexts>, "a": "x"}`.
fn expandTermA(contexts: []const u8) !void {
    const allocator = std.testing.allocator;
    const text = try std.fmt.allocPrint(allocator, "{{\"@context\":{s},\"a\":\"x\"}}", .{contexts});
    defer allocator.free(text);
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, text, .{}, &err);
    defer doc.deinit();
    freeValue(allocator, try expand(allocator, doc.root, .{ .document_loader = protectedLoader }));
}

test "SONNY-8483: protected terms cannot be redefined" {
    const Case = struct { contexts: []const u8, want: ?anyerror };
    const redefined = Error.ProtectedTermRedefinition;
    const cases = [_]Case{
        // Protected by the context or by the term.
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},{\"a\":\"http://evil\"}]", .want = redefined },
        .{ .contexts = "[{\"a\":{\"@id\":\"http://a\",\"@protected\":true}},{\"a\":\"http://evil\"}]", .want = redefined },
        .{ .contexts = "[{\"a\":\"http://a\",\"@protected\":true},{\"a\":\"http://evil\"}]", .want = redefined },
        .{ .contexts = "[\"https://protected\",{\"a\":\"http://evil\"}]", .want = redefined },
        // Removed, or changed in something other than the IRI.
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},{\"a\":null}]", .want = redefined },
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},{\"a\":{\"@id\":\"http://a\",\"@type\":\"@id\"}}]", .want = redefined },
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},null]", .want = Error.InvalidContextNullification },
        // The same definition is allowed, and leaves the term protected.
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},{\"a\":\"http://a\"}]", .want = null },
        .{ .contexts = "[\"https://protected\",\"https://protected\"]", .want = null },
        .{ .contexts = "[{\"@protected\":true,\"a\":\"http://a\"},{\"a\":\"http://a\"},{\"a\":\"http://evil\"}]", .want = redefined },
        // Not protected.
        .{ .contexts = "[{\"a\":\"http://a\"},{\"a\":\"http://b\"},null]", .want = null },
        .{ .contexts = "[{\"@protected\":true,\"a\":{\"@id\":\"http://a\",\"@protected\":false}},{\"a\":\"http://b\"}]", .want = null },
        .{ .contexts = "[{\"@protected\":true,\"c\":\"http://c\"},{\"a\":\"http://b\"}]", .want = null },
        // A context may override what it imports; the two are one context, so
        // the protection covers both.
        .{ .contexts = "{\"@import\":\"https://protected\",\"a\":\"http://own\"}", .want = null },
        .{ .contexts = "[{\"@import\":\"https://protected\",\"c\":\"http://c\"},{\"c\":\"http://evil\"}]", .want = redefined },
        .{ .contexts = "[{\"@import\":\"https://protected\",\"@protected\":false},{\"b\":\"http://evil\"}]", .want = null },
        .{ .contexts = "[{\"@protected\":true,\"b\":\"http://own\"},{\"@import\":\"https://protected\"}]", .want = redefined },
        // A value that is no boolean does not silently mean "not protected".
        .{ .contexts = "{\"@protected\":\"true\",\"a\":\"http://a\"}", .want = Error.InvalidProtectedValue },
        .{ .contexts = "{\"a\":{\"@id\":\"http://a\",\"@protected\":1}}", .want = Error.InvalidProtectedValue },
    };
    for (cases) |case| {
        const result = if (case.want) |want|
            std.testing.expectError(want, expandTermA(case.contexts))
        else
            expandTermA(case.contexts);
        result catch |e| {
            std.debug.print("contexts: {s}\n", .{case.contexts});
            return e;
        };
    }
}

test "SONNY-8483: a nested object cannot redefine a protected term" {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator,
        \\{"@context":{"@protected":true,"a":"http://a"},"http://b":{"@context":{"a":"http://evil"},"a":"x"}}
    , .{}, &err);
    defer doc.deinit();
    try std.testing.expectError(Error.ProtectedTermRedefinition, expand(allocator, doc.root, .{}));
}

/// A document of two nodes with the same `@id` and `count` other members each,
/// whose keys and values `memberOf` writes.
fn twoNodes(a: std.mem.Allocator, count: usize, comptime memberOf: fn (*std.Io.Writer, usize, usize) std.Io.Writer.Error!void) !json.Document {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    try w.writeByte('[');
    for (0..2) |node| {
        if (node > 0) try w.writeByte(',');
        try w.writeAll("{\"@id\":\"http://a.example/x\"");
        for (0..count) |i| {
            try w.writeByte(',');
            try memberOf(w, node, i);
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
    var err = json.ParseError.init();
    return json.parse(a, text.written(), .{}, &err);
}

test "SONNY-8483: merging nodes takes time linear in their members" {
    const a = std.testing.allocator;
    const write = struct {
        fn distinct(w: *std.Io.Writer, node: usize, i: usize) std.Io.Writer.Error!void {
            try w.print("\"http://a.example/{d}/{d}\":{d}", .{ node, i, i });
        }
        fn same(w: *std.Io.Writer, node: usize, i: usize) std.Io.Writer.Error!void {
            try w.print("\"http://a.example/{d}\":{d}", .{ i, node });
        }
    };
    inline for (.{ write.distinct, write.same }, .{ 40_000, 20_000 }) |member, expected| {
        var doc = try twoNodes(a, 20_000, member);
        defer doc.deinit();
        var processor = Processor.init(a, .{ .max_operations = 1_000_000 });
        defer processor.deinit();
        const flat = try processor.flatten(doc.root, null);
        defer freeValue(a, flat);
        const node = flat.obj[0].v.arr[0].obj;
        try std.testing.expectEqual(1 + expected, node.len);
        // In the order of the document
        try std.testing.expectEqualStrings("@id", node[0].k);
        for (node[1..], 0..) |m, i| {
            const suffix = m.k[std.mem.lastIndexOfScalar(u8, m.k, '/').? + 1 ..];
            try std.testing.expectEqual(i % 20_000, try std.fmt.parseInt(usize, suffix, 10));
        }
    }
}

test "SONNY-8483: merging values takes time linear in their number" {
    const a = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    // One node, mentioned 30,000 times with 15,000 different values
    for (0..30_000) |i| {
        try w.print("{c}{{\"@id\":\"http://a.example/x\",\"http://a.example/p\":[\"v{d}\"]}}", .{ @as(u8, if (i == 0) '[' else ','), i % 15_000 });
    }
    try w.writeByte(']');
    var err = json.ParseError.init();
    var doc = try json.parse(a, text.written(), .{}, &err);
    defer doc.deinit();
    var processor = Processor.init(a, .{ .max_operations = 1_000_000 });
    defer processor.deinit();
    const flat = try processor.flatten(doc.root, null);
    defer freeValue(a, flat);
    const values = flat.obj[0].v.arr[0].obj[1].v.arr;
    try std.testing.expectEqual(15_000, values.len);
    try std.testing.expectEqualStrings("v14999", values[14_999].str);
}

test "SONNY-8483: comparing merged values is accounted for" {
    const a = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    // The same value twice, with its members in the opposite order
    try w.writeByte('[');
    for (0..2) |node| {
        if (node > 0) try w.writeByte(',');
        try w.writeAll("{\"@id\":\"http://a.example/x\",\"http://a.example/p\":[0,{\"http://a.example/q\":0");
        for (0..5_000) |i| {
            const n = if (node == 0) i else 4_999 - i;
            try w.print(",\"http://a.example/{d}\":{d}", .{ n, n });
        }
        try w.writeAll("}]}");
    }
    try w.writeByte(']');
    var err = json.ParseError.init();
    var doc = try json.parse(a, text.written(), .{}, &err);
    defer doc.deinit();
    var processor = Processor.init(a, .{ .max_operations = 1_000_000 });
    defer processor.deinit();
    try std.testing.expectError(error.ProcessingLimitExceeded, processor.flatten(doc.root, null));
}

test "SONNY-8483: copies made by a frame are accounted for" {
    const a = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    // 1,000 terms of the frame name the same property of 10,000 values.
    try w.writeAll("{\"frame\":{\"@context\":{\"p\":\"http://a.example/p\"");
    for (0..1000) |i| try w.print(",\"p{d}\":\"http://a.example/p\"", .{i});
    try w.writeAll("},\"p\":true");
    for (0..1000) |i| try w.print(",\"p{d}\":true", .{i});
    try w.writeAll("},\"document\":{\"http://a.example/p\":[0");
    for (1..10_000) |i| try w.print(",{d}", .{i});
    try w.writeAll("]}}");
    var err = json.ParseError.init();
    var doc = try json.parse(a, text.written(), .{}, &err);
    defer doc.deinit();
    const input = doc.root.obj[1].v;

    // The terms are one property, whose values are copied once.
    const single = try frame(a, input, doc.root.obj[0].v, .{ .max_operations = 200_000 });
    defer freeValue(a, single);
    try std.testing.expectEqual(10_000, single.obj[0].v.arr.len);

    // The budget is enough to expand the document, but not to copy it as well.
    const small: Options = .{ .max_operations = 15_000 };
    const expanded = try expand(a, input, small);
    defer freeValue(a, expanded);
    const one_term: json.Value = .{ .obj = @constCast(&[_]json.Member{.{ .k = "http://a.example/p", .v = .{ .bool = true } }}) };
    try std.testing.expectError(error.ProcessingLimitExceeded, frame(a, input, one_term, small));
}

fn fetchLargeContext(_: []const u8) RemoteContextLoader.FetchError![]const u8 {
    const text = std.testing.allocator.alloc(u8, 100_002) catch return error.NetworkError;
    @memset(text, 'x');
    text[0] = '"';
    text[text.len - 1] = '"';
    return text;
}

test "SONNY-8483: the loader limits the memory of evicted contexts" {
    const a = std.testing.allocator;
    var loader = RemoteContextLoader.init(a);
    defer loader.deinit();
    loader.setFetchFunction(fetchLargeContext);
    loader.max_cache_size = 1;
    loader.max_retained_bytes = 1_000_000;

    var loaded: usize = 0;
    var url_buf: [32]u8 = undefined;
    for (0..50) |i| {
        const url = try std.fmt.bufPrint(&url_buf, "https://a.example/{d}", .{i});
        if (loader.loadContext(url) != null) loaded += 1;
    }
    try std.testing.expect(loaded >= 3 and loaded < 10);
    const context: json.Value = .{ .str = "x" ** 1000 };
    loader.max_retained_bytes = loader.cached_bytes + loader.evicted_bytes;
    try std.testing.expectError(error.CacheLimitExceeded, loader.preloadContext("https://a.example/p", context));

    // Releasing them makes room again, also for a full cache.
    loader.releaseEvicted();
    try loader.preloadContext("https://a.example/p", context);
    try std.testing.expect(loader.loadContext("https://a.example/again") != null);
}

var remote_document: json.Value = .null;

fn remoteDocumentLoader(_: []const u8) ?json.Value {
    return remote_document;
}

test "SONNY-8483: a remote context is the @context of its document" {
    const allocator = std.testing.allocator;
    const by_url = "\"https://c.example/\"";
    const by_import = "{\"@import\":\"https://c.example/\"}";
    const wrapped =
        \\{"@context":{"a":"http://a.example/a","@base":"http://evil.example/"},"b":"http://a.example/b"}
    ;
    const cases = [_]struct { document: []const u8, context: []const u8, want: ?anyerror }{
        .{ .document = wrapped, .context = by_url, .want = null },
        .{ .document = wrapped, .context = by_import, .want = null },
        .{ .document = "{\"@context\":[" ++ "{\"a\":\"http://a.example/a\"}]}", .context = by_url, .want = null },
        // No context document
        .{ .document = "{\"a\":\"http://a.example/a\"}", .context = by_url, .want = Error.InvalidRemoteContext },
        .{ .document = "{\"a\":\"http://a.example/a\"}", .context = by_import, .want = Error.InvalidRemoteContext },
        .{ .document = "[{\"@context\":{}}]", .context = by_url, .want = Error.InvalidRemoteContext },
        .{ .document = "null", .context = by_url, .want = Error.InvalidRemoteContext },
        // An import needs an object.
        .{ .document = "{\"@context\":[{}]}", .context = by_import, .want = Error.InvalidRemoteContext },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}, context: {s}\n", .{ case.document, case.context });
        var err = json.ParseError.init();
        var remote = try json.parse(allocator, case.document, .{}, &err);
        defer remote.deinit();
        remote_document = remote.root;
        const text = try std.fmt.allocPrint(allocator, "{{\"@context\":{s},\"a\":\"x\",\"b\":\"x\"}}", .{case.context});
        defer allocator.free(text);
        var doc = try json.parse(allocator, text, .{}, &err);
        defer doc.deinit();
        const result = expand(allocator, doc.root, .{ .document_loader = remoteDocumentLoader });
        if (case.want) |want| {
            try std.testing.expectError(want, result);
            continue;
        }
        const expanded = try result;
        defer freeValue(allocator, expanded);
        // Members next to @context are not part of the context.
        try std.testing.expectEqualStrings("http://a.example/a", expanded.obj[0].k);
        try std.testing.expectEqual(1, expanded.obj.len);
    }
}

test "SONNY-8483: scoped contexts are an error" {
    const allocator = std.testing.allocator;
    const documents = [_][]const u8{
        // Property-scoped, type-scoped, and one that only removes terms
        \\{"@context":{"p":{"@id":"http://a.example/p","@context":{"q":"http://a.example/q"}}},"p":{"q":"x"}}
        ,
        \\{"@context":{"T":{"@id":"http://a.example/T","@context":{"q":"http://a.example/q"}}},"@type":"T","q":"x"}
        ,
        \\{"@context":{"p":{"@id":"http://a.example/p","@context":null}}}
        ,
        \\{"@context":{"@propagate":false,"q":"http://a.example/q"},"q":"x"}
        ,
    };
    for (documents) |text| {
        errdefer std.debug.print("document: {s}\n", .{text});
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, text, .{}, &err);
        defer doc.deinit();
        try std.testing.expectError(Error.ScopedContextNotSupported, expand(allocator, doc.root, .{}));
        try std.testing.expectError(Error.ScopedContextNotSupported, toNQuads(allocator, doc.root, .{}));
    }
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, "{\"@context\":{\"@propagate\":true},\"@id\":\"http://a.example/\"}", .{}, &err);
    defer doc.deinit();
    freeValue(allocator, try expand(allocator, doc.root, .{}));
}

test "SONNY-8483: N-Quads have types, languages and lists" {
    const xsd = "http://www.w3.org/2001/XMLSchema#";
    const rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
    const cases = [_]struct { document: []const u8, want: []const u8 }{
        // Value objects
        .{ .document = "{\"@id\":\"http://a\",\"http://p\":[{\"@value\":\"x\",\"@language\":\"en-GB\"},{\"@value\":\"y\",\"@type\":\"http://t\"},{\"@value\":null}]}", .want = "<http://a> <http://p> \"x\"@en-GB .\n<http://a> <http://p> \"y\"^^<http://t> .\n" },
        // Types of nodes, by term, prefix and vocabulary
        .{ .document = "{\"@context\":{\"@vocab\":\"http://v/\",\"ex\":\"http://e/\",\"T\":\"ex:t\",\"id\":\"@id\",\"type\":\"@type\"},\"id\":\"ex:a\",\"type\":[\"T\",\"ex:u\",\"V\"],\"p\":\"x\"}", .want = "<http://e/a> <" ++ rdf ++ "type> <http://e/t> .\n<http://e/a> <" ++ rdf ++ "type> <http://e/u> .\n<http://e/a> <" ++ rdf ++ "type> <http://v/V> .\n<http://e/a> <http://v/p> \"x\" .\n" },
        // Types and languages of terms
        .{ .document = "{\"@context\":{\"@base\":\"http://b/c/\",\"@language\":\"de\",\"xsd\":\"" ++ xsd ++ "\",\"i\":{\"@id\":\"http://i\",\"@type\":\"@id\"},\"d\":{\"@id\":\"http://d\",\"@type\":\"xsd:date\"},\"e\":{\"@id\":\"http://e\",\"@language\":\"en\"},\"n\":{\"@id\":\"http://n\",\"@language\":null},\"g\":\"http://g\"},\"@id\":\"a\",\"i\":\"../x\",\"d\":\"2020-01-01\",\"e\":\"x\",\"n\":\"x\",\"g\":\"x\"}", .want = "<http://b/c/a> <http://i> <http://b/x> .\n<http://b/c/a> <http://d> \"2020-01-01\"^^<" ++ xsd ++ "date> .\n<http://b/c/a> <http://e> \"x\"@en .\n<http://b/c/a> <http://n> \"x\" .\n<http://b/c/a> <http://g> \"x\"@de .\n" },
        // Native values
        .{ .document = "{\"@id\":\"http://a\",\"http://p\":[1,-20,1.0,1e3,0,true,2.5,-1.5e-7,1e21,1e30]}", .want = "<http://a> <http://p> \"1\"^^<" ++ xsd ++ "integer> .\n<http://a> <http://p> \"-20\"^^<" ++ xsd ++ "integer> .\n<http://a> <http://p> \"1\"^^<" ++ xsd ++ "integer> .\n<http://a> <http://p> \"1000\"^^<" ++ xsd ++ "integer> .\n<http://a> <http://p> \"0\"^^<" ++ xsd ++ "integer> .\n<http://a> <http://p> \"true\"^^<" ++ xsd ++ "boolean> .\n<http://a> <http://p> \"2.5E0\"^^<" ++ xsd ++ "double> .\n<http://a> <http://p> \"-1.5E-7\"^^<" ++ xsd ++ "double> .\n<http://a> <http://p> \"1.0E21\"^^<" ++ xsd ++ "double> .\n<http://a> <http://p> \"1.0E30\"^^<" ++ xsd ++ "double> .\n" },
        .{ .document = "{\"@id\":\"http://a\",\"http://p\":{\"@value\":1,\"@type\":\"" ++ xsd ++ "double\"}}", .want = "<http://a> <http://p> \"1.0E0\"^^<" ++ xsd ++ "double> .\n" },
        // Lists, by keyword and by container
        .{ .document = "{\"@id\":\"http://a\",\"http://p\":{\"@list\":[\"x\",null,\"y\"]}}", .want = "_:b0 <" ++ rdf ++ "first> \"x\" .\n_:b0 <" ++ rdf ++ "rest> _:b1 .\n_:b1 <" ++ rdf ++ "first> \"y\" .\n_:b1 <" ++ rdf ++ "rest> <" ++ rdf ++ "nil> .\n<http://a> <http://p> _:b0 .\n" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":\"@list\"}},\"@id\":\"http://a\",\"p\":[]}", .want = "<http://a> <http://p> <" ++ rdf ++ "nil> .\n" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":\"@list\"}},\"@id\":\"http://a\",\"p\":[[\"x\"]]}", .want = "_:b0 <" ++ rdf ++ "first> \"x\" .\n_:b0 <" ++ rdf ++ "rest> <" ++ rdf ++ "nil> .\n_:b1 <" ++ rdf ++ "first> _:b0 .\n_:b1 <" ++ rdf ++ "rest> <" ++ rdf ++ "nil> .\n<http://a> <http://p> _:b1 .\n" },
        .{ .document = "{\"@id\":\"http://a\",\"http://p\":{\"@set\":[\"x\",[\"y\"]]}}", .want = "<http://a> <http://p> \"x\" .\n<http://a> <http://p> \"y\" .\n" },
        // Graphs
        .{ .document = "{\"@context\":{\"p\":\"http://p\"},\"@graph\":[{\"@id\":\"http://a\",\"p\":\"x\"}]}", .want = "<http://a> <http://p> \"x\" .\n" },
        .{ .document = "{\"@id\":\"http://g\",\"@graph\":[{\"@id\":\"http://a\",\"http://p\":\"x\"}]}", .want = "<http://a> <http://p> \"x\" <http://g> .\n" },
        // A prefix keeps its meaning in a term when it gets another one.
        .{ .document = "{\"@context\":[{\"ex\":\"http://e/\",\"p\":\"ex:p\"},{\"ex\":\"http://f/\"}],\"@id\":\"ex:a\",\"p\":\"x\"}", .want = "<http://f/a> <http://e/p> \"x\" .\n" },
        // Without a meaning
        .{ .document = "{\"@context\":{\"@vocab\":\"http://v/\",\"p\":null},\"@id\":\"http://a\",\"p\":\"x\"}", .want = "" },
        .{ .document = "{\"@id\":\"http://a\",\"p\":\"x\"}", .want = "" },
        .{ .document = "[\"x\",{\"@value\":\"x\"},{\"@list\":[\"x\"]}]", .want = "" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        try expectNQuads(case.document, case.want);
    }
}

test "SONNY-8483: what N-Quads output does not support is an error" {
    const unsupported = Error.NQuadsUnsupported;
    const cases = [_]struct { document: []const u8, want: anyerror }{
        .{ .document = "{\"@id\":\"http://a\",\"@reverse\":{\"http://p\":{\"@id\":\"http://b\"}}}", .want = unsupported },
        .{ .document = "{\"@id\":\"http://a\",\"@included\":[{\"@id\":\"http://b\"}]}", .want = unsupported },
        .{ .document = "{\"@id\":\"http://a\",\"@nest\":{\"http://p\":\"x\"}}", .want = unsupported },
        .{ .document = "{\"@id\":\"http://a\",\"@unknown\":\"x\"}", .want = unsupported },
        .{ .document = "{\"http://p\":{\"@value\":{\"a\":1},\"@type\":\"@json\"}}", .want = unsupported },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@type\":\"http://t\",\"@language\":\"en\"}}", .want = unsupported },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@language\":\"en> .\"}}", .want = unsupported },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@id\":\"http://b\"}}", .want = unsupported },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@type\":\"t\"}}", .want = Error.InvalidIri },
        .{ .document = "{\"http://p\":1e999}", .want = unsupported },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":\"@language\"}},\"p\":{\"en\":\"x\"}}", .want = unsupported },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":[\"@graph\",\"@id\"]}},\"p\":{}}", .want = unsupported },
        .{ .document = "{\"@context\":{\"p\":{\"@reverse\":\"http://p\"}},\"p\":{\"@id\":\"http://b\"}}", .want = unsupported },
        .{ .document = "{\"@id\":\"relative\",\"http://p\":\"x\"}", .want = Error.InvalidIri },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@type\":\"@id\"}},\"p\":\"relative\"}", .want = Error.InvalidIri },
        .{ .document = "{\"@context\":{\"a\":\"b:x\",\"b\":\"a:x\"}}", .want = Error.CyclicIriMapping },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        try std.testing.expectError(case.want, expectNQuads(case.document, null));
    }
}

test "SONNY-8483: the default budget is enough for 100,000 values and 4,000 terms" {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const terms = (try nestedContextDocument(a, 4000, 1)).obj[0].v;
    // 10,000 nodes with an @id and 9 properties
    const nodes = try a.alloc(json.Value, 10_000);
    for (nodes, 0..) |*node, i| {
        const members = try a.alloc(json.Member, 10);
        members[0] = .{ .k = "@id", .v = .{ .str = try std.fmt.allocPrint(a, "http://a.example/{d}", .{i}) } };
        for (members[1..], 0..) |*member, j| member.* = .{
            .k = try std.fmt.allocPrint(a, "t{d}", .{j * 400}),
            .v = .{ .str = "an ordinary value" },
        };
        node.* = .{ .obj = members };
    }
    var members = [_]json.Member{ .{ .k = "@context", .v = terms }, .{ .k = "@graph", .v = .{ .arr = nodes } } };
    try runEveryOperation(std.heap.smp_allocator, .{ .obj = &members }, terms);
}

// =============================================================================
// SONNY-8483: expansion of IRIs and values
// =============================================================================

const Operation = enum { expand, compact, flatten, frame };

/// Run `operation` on the JSON text `document`, with `argument` as its context
/// or frame, and compare the output with `want`.
fn expectOutput(operation: Operation, document: []const u8, argument: []const u8, options: Options, want: []const u8) !void {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, document, .{}, &err);
    defer doc.deinit();
    var arg = try json.parse(allocator, argument, .{}, &err);
    defer arg.deinit();
    const result = try switch (operation) {
        .expand => expand(allocator, doc.root, options),
        .compact => compact(allocator, doc.root, arg.root, options),
        .flatten => flatten(allocator, doc.root, null, options),
        .frame => frame(allocator, doc.root, arg.root, options),
    };
    defer freeValue(allocator, result);
    const text = try json.stringify(allocator, result);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(want, text);
}

test "SONNY-8483: expansion follows the order of the IRI expansion algorithm" {
    const cases = [_]struct { document: []const u8, want: []const u8 }{
        // Types: term, prefix, IRI, vocabulary, blank node label
        .{
            .document =
            \\{"@context":{"@vocab":"http://v/","ex":"http://e/","T":"ex:t"},"@type":["T","ex:u","http://a/A","urn:x:y","V","_:b"]}
            ,
            .want =
            \\{"@type":["http://e/t","http://e/u","http://a/A","urn:x:y","http://v/V","_:b"]}
            ,
        },
        .{ .document = "{\"@context\":{\"Person\":\"http://s/Person\",\"type\":\"@type\"},\"type\":\"Person\"}", .want = "{\"@type\":\"http://s/Person\"}" },
        // Keys: the vocabulary is the last resort.
        .{
            .document =
            \\{"@context":{"@vocab":"http://v/","ex":"http://e/"},"http://a/p":1,"urn:x":2,"ex:p":3,"p":4,"_:p":5,"ex://p":6}
            ,
            .want =
            \\{"http://a/p":1,"urn:x":2,"http://e/p":3,"http://v/p":4,"_:p":5,"ex://p":6}
            ,
        },
        // Literals are no IRIs.
        .{ .document = "{\"@context\":{\"@vocab\":\"http://v/\"},\"p\":[\"x\",\"http://a/x\",\"p\"]}", .want = "{\"http://v/p\":[\"x\",\"http://a/x\",\"p\"]}" },
        // Identifiers: neither terms nor the vocabulary, but the base
        .{
            .document =
            \\{"@context":{"@base":"http://b/c/","@vocab":"http://v/","ex":"http://e/","T":"ex:t"},"@id":"T","p":[{"@id":"ex:t"},{"@id":"../x"}]}
            ,
            .want =
            \\{"@id":"http://b/c/T","http://v/p":[{"@id":"http://e/t"},{"@id":"http://b/x"}]}
            ,
        },
        // A vocabulary that is relative to the base
        .{ .document = "{\"@context\":{\"@vocab\":\"v#\",\"@base\":\"http://b/\"},\"p\":1}", .want = "{\"http://b/v#p\":1}" },
        // Without a base or a vocabulary
        .{ .document = "{\"@id\":\"a\",\"@type\":\"T\",\"p\":1}", .want = "{\"@id\":\"a\",\"@type\":\"T\"}" },
        // A term that is null has no meaning, whatever the vocabulary is.
        .{ .document = "{\"@context\":{\"@vocab\":\"http://v/\",\"n\":null},\"n\":1,\"p\":2}", .want = "{\"http://v/p\":2}" },
        // Two names of one property
        .{ .document = "{\"@context\":{\"p\":\"http://p\"},\"p\":1,\"http://p\":[2,3]}", .want = "{\"http://p\":[1,2,3]}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        try expectOutput(.expand, case.document, "null", .{}, case.want);
    }
    try expectOutput(.expand, "{\"@id\":\"a\",\"@type\":\"T\"}", "null", .{ .base = "http://b/" }, "{\"@id\":\"http://b/a\",\"@type\":\"http://b/T\"}");
}

test "SONNY-8483: expansion gives values the types and languages of their terms" {
    const cases = [_]struct { document: []const u8, want: []const u8 }{
        .{
            .document =
            \\{"@context":{"@base":"http://b/","@vocab":"http://v/","i":{"@type":"@id"},"t":{"@type":"@vocab"},"d":{"@type":"http://t/date"},"n":{"@type":"@none"}},"i":["x",1],"t":"T","d":["2020",2,null],"n":"x"}
            ,
            .want =
            \\{"http://v/i":[{"@id":"http://b/x"},1],"http://v/t":{"@id":"http://v/T"},"http://v/d":[{"@value":"2020","@type":"http://t/date"},{"@value":2,"@type":"http://t/date"}],"http://v/n":"x"}
            ,
        },
        .{
            .document =
            \\{"@context":{"@vocab":"http://v/","@language":"de","@direction":"ltr","e":{"@language":"en"},"n":{"@language":null,"@direction":null},"r":{"@direction":"rtl"}},"p":["x",1],"e":"x","n":"x","r":"x"}
            ,
            .want =
            \\{"http://v/p":[{"@value":"x","@language":"de","@direction":"ltr"},1],"http://v/e":{"@value":"x","@language":"en","@direction":"ltr"},"http://v/n":"x","http://v/r":{"@value":"x","@language":"de","@direction":"rtl"}}
            ,
        },
        // Lists and sets
        .{
            .document =
            \\{"@context":{"@vocab":"http://v/","l":{"@container":"@list","@type":"@id"},"s":{"@container":"@set"}},"l":["http://a",["http://b"]],"s":[1],"p":{"@list":[1,null]},"q":{"@set":[1,[2]]}}
            ,
            .want =
            \\{"http://v/l":{"@list":[{"@id":"http://a"},{"@list":[{"@id":"http://b"}]}]},"http://v/s":[1],"http://v/p":{"@list":[1]},"http://v/q":[1,[2]]}
            ,
        },
        .{ .document = "{\"@context\":{\"l\":{\"@id\":\"http://l\",\"@container\":\"@list\"}},\"l\":{\"@list\":[1]}}", .want = "{\"http://l\":{\"@list\":[1]}}" },
        // Value objects and JSON
        .{
            .document =
            \\{"@context":{"@vocab":"http://v/","@language":"de","j":{"@type":"@json"}},"p":[{"@value":"T","@type":"T"},{"@value":"x"},{"@value":null},{"@value":"x","@language":"en","@index":"i"},{"@value":{"@id":"p"},"@type":"@json"}],"j":{"p":["x",null]}}
            ,
            .want =
            \\{"http://v/p":[{"@value":"T","@type":"http://v/T"},{"@value":"x"},{"@value":"x","@language":"en","@index":"i"},{"@value":{"@id":"p"},"@type":"@json"}],"http://v/j":{"@value":{"p":["x",null]},"@type":"@json"}}
            ,
        },
        .{ .document = "{\"@context\":{\"@vocab\":\"http://v/\"},\"@graph\":[{\"@id\":\"_:a\",\"@reverse\":{\"p\":{\"@id\":\"_:b\"}}}],\"@included\":{\"p\":1}}", .want = "{\"@graph\":[{\"@id\":\"_:a\",\"@reverse\":{\"http://v/p\":{\"@id\":\"_:b\"}}}],\"@included\":{\"http://v/p\":1}}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        try expectOutput(.expand, case.document, "null", .{}, case.want);
    }
}

test "SONNY-8483: what expansion does not support is an error" {
    const allocator = std.testing.allocator;
    const unsupported = Error.ExpansionUnsupported;
    const cases = [_]struct { document: []const u8, want: anyerror = unsupported }{
        // Terms
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":\"@language\"}},\"p\":{\"en\":\"x\"}}" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":\"@index\"}},\"p\":{\"a\":1}}" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@container\":[\"@graph\",\"@id\"]}},\"p\":{}}" },
        .{ .document = "{\"@context\":{\"p\":{\"@reverse\":\"http://p\"}},\"p\":{\"@id\":\"http://b\"}}" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@nest\":\"@nest\"}},\"p\":1}" },
        .{ .document = "{\"@context\":{\"p\":{\"@id\":\"http://p\",\"@type\":\"date\"}},\"p\":\"x\"}", .want = Error.InvalidIri },
        .{ .document = "{\"@context\":{\"T\":null},\"@type\":\"T\"}", .want = Error.InvalidIri },
        // Keywords
        .{ .document = "{\"@nest\":{\"http://p\":1}}" },
        .{ .document = "{\"@unknown\":1}" },
        .{ .document = "{\"@none\":1}" },
        .{ .document = "{\"@language\":\"en\"}" },
        .{ .document = "{\"@id\":1}" },
        .{ .document = "{\"@id\":[\"http://a\"]}" },
        .{ .document = "{\"@id\":\"@type\"}" },
        .{ .document = "{\"@type\":{}}" },
        .{ .document = "{\"@type\":[1]}" },
        .{ .document = "{\"@type\":\"@json\"}" },
        .{ .document = "{\"@reverse\":{\"@id\":\"http://a\"}}" },
        .{ .document = "{\"@context\":{\"id\":\"@id\"},\"@id\":\"http://a\",\"id\":\"http://b\"}" },
        // Value objects and lists
        .{ .document = "{\"http://p\":{\"@value\":{\"a\":1}}}" },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@type\":\"http://t\",\"@language\":\"en\"}}" },
        .{ .document = "{\"http://p\":{\"@value\":1,\"@language\":\"en\"}}" },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@direction\":\"up\"}}" },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@id\":\"http://b\"}}" },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"@type\":\"t\"}}", .want = Error.InvalidIri },
        .{ .document = "{\"http://p\":{\"@list\":[1],\"http://q\":1}}" },
        .{ .document = "{\"http://p\":{\"@list\":[[1]]}}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        var err = json.ParseError.init();
        var doc = try json.parse(allocator, case.document, .{}, &err);
        defer doc.deinit();
        if (expand(allocator, doc.root, .{})) |result| {
            freeValue(allocator, result);
            return error.TestExpectedError;
        } else |e| try std.testing.expectEqual(case.want, e);
    }
}

test "SONNY-8483: compaction keeps the meaning of names and values" {
    const cases = [_]struct { document: []const u8, context: []const u8, want: ?[]const u8 }{
        // Only names, types and references are IRIs.
        .{
            .document = "{\"@id\":\"http://e/p\",\"@type\":[\"http://e/p\"],\"http://e/p\":[\"http://e/p\",\"http://e/x\"]}",
            .context = "{\"ex\":\"http://e/\",\"p\":\"ex:p\"}",
            .want = "{\"@id\":\"ex:p\",\"@type\":\"p\",\"p\":[\"http://e/p\",\"http://e/x\"]}",
        },
        // Values that the term gives the same type or language back
        .{
            .document = "{\"http://i\":{\"@id\":\"http://e/x\"},\"http://d\":{\"@value\":\"2020\",\"@type\":\"http://t\"},\"http://l\":{\"@value\":\"x\",\"@language\":\"en\"}}",
            .context = "{\"ex\":\"http://e/\",\"i\":{\"@id\":\"http://i\",\"@type\":\"@id\"},\"d\":{\"@id\":\"http://d\",\"@type\":\"http://t\"},\"l\":{\"@id\":\"http://l\",\"@language\":\"en\"}}",
            .want = "{\"i\":\"ex:x\",\"d\":\"2020\",\"l\":\"x\"}",
        },
        // and others
        .{
            .document = "{\"http://i\":\"x\",\"http://d\":[1,{\"@value\":1,\"@type\":\"http://u\"}],\"http://l\":[\"x\",1,{\"@value\":\"x\",\"@language\":\"en\"}]}",
            .context = "{\"@language\":\"de\",\"i\":{\"@id\":\"http://i\",\"@type\":\"@id\"},\"d\":{\"@id\":\"http://d\",\"@type\":\"http://t\"},\"l\":\"http://l\"}",
            .want = "{\"i\":{\"@value\":\"x\"},\"d\":[{\"@value\":1},{\"@value\":1,\"@type\":\"http://u\"}],\"l\":[{\"@value\":\"x\"},1,{\"@value\":\"x\",\"@language\":\"en\"}]}",
        },
        // Terms that would make something else of the value
        .{ .document = "{\"http://p\":1}", .context = "{\"p\":{\"@id\":\"http://p\",\"@container\":\"@list\"}}", .want = "{\"http://p\":1}" },
        .{ .document = "{\"http://p\":{\"@id\":\"http://a\"}}", .context = "{\"p\":{\"@id\":\"http://p\",\"@reverse\":true}}", .want = "{\"http://p\":{\"@id\":\"http://a\"}}" },
        // A name for something else
        .{ .document = "{\"http://e/p\":1}", .context = "{\"ex\":\"http://e/\",\"ex:p\":\"http://q\"}", .want = "{\"http://e/p\":1}" },
        .{ .document = "{\"http://p\":1}", .context = "{\"http://p\":\"http://q\"}", .want = null },
        .{ .document = "{\"http://p\":1}", .context = "{\"http://p\":null}", .want = null },
        .{ .document = "{\"p\":1}", .context = "{\"p\":\"http://p\"}", .want = "{}" },
        .{ .document = "{\"p\":1}", .context = "{\"@vocab\":\"http://v/\"}", .want = "{}" },
        .{ .document = "{\"@type\":\"T\"}", .context = "{\"T\":\"http://T\"}", .want = null },
        .{ .document = "{\"@id\":\"a\"}", .context = "{\"@base\":\"http://b/\"}", .want = null },
        .{ .document = "{\":p\":1}", .context = "{\"q\":\"http://q\",\":p\":null}", .want = "{\":p\":1}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        if (case.want) |want| {
            try expectOutput(.compact, case.document, case.context, .{}, want);
        } else {
            try std.testing.expectError(Error.ExpansionUnsupported, expectOutput(.compact, case.document, case.context, .{}, ""));
        }
    }
}

test "SONNY-8483: flattening and framing take values for values" {
    const document =
        \\{"@context":{"@vocab":"http://v/","@language":"en","k":{"@type":"@id"}},"@graph":[{"@id":"http://a","@type":"T","p":"x","k":"http://b","l":{"@list":[{"@id":"http://c","q":1}]}}]}
    ;
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var doc = try json.parse(allocator, document, .{}, &err);
    defer doc.deinit();
    const flat = try flatten(allocator, doc.root, null, .{});
    defer freeValue(allocator, flat);
    // The nodes a, b and c; neither the graph nor the value
    try std.testing.expectEqual(3, flat.obj[0].v.arr.len);
    for ([_][]const u8{ "http://a", "http://b", "http://c" }) |id| try std.testing.expect(findNode(flat, id) != null);
    for ([_][]const u8{
        "{\"@id\":\"http://g\",\"@graph\":[{\"http://p\":1}]}",
        "{\"@reverse\":{\"http://p\":{\"@id\":\"http://a\"}}}",
        "{\"@included\":[{\"http://p\":1}]}",
    }) |text| try std.testing.expectError(Error.ExpansionUnsupported, expectOutput(.flatten, text, "null", .{}, ""));

    const nodes =
        \\[{"@context":{"@vocab":"http://v/","@language":"en","k":{"@type":"@id"}},"@id":"http://a","@type":"T","p":"x","k":"http://b","q":1}]
    ;
    try expectOutput(.frame, nodes, "{\"@context\":{\"@vocab\":\"http://v/\"},\"@type\":\"T\",\"p\":{},\"k\":{}}", .{},
        \\[{"@type":"http://v/T","http://v/p":{"@value":"x","@language":"en"},"http://v/k":{"@id":"http://b"}}]
    );
    try expectOutput(.frame, nodes, "{\"@type\":\"T\",\"p\":{}}", .{}, "[]");
    try std.testing.expectError(Error.ExpansionUnsupported, expectOutput(.frame, nodes, "{\"@explicit\":true}", .{}, ""));
}

test "SONNY-8483: N-Quads output accounts for language tags" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tag = try arena.allocator().alloc(u8, 70_000);
    @memset(tag, 'a');
    const strings = try arena.allocator().alloc(json.Value, 10_000);
    @memset(strings, .{ .str = "" });
    // From the context, and from each value
    var context = [_]json.Member{.{ .k = "@language", .v = .{ .str = tag } }};
    var members = [_]json.Member{ .{ .k = "@context", .v = .{ .obj = &context } }, .{ .k = "http://a/p", .v = .{ .arr = strings } } };
    if (toNQuads(a, .{ .obj = &members }, .{ .max_operations = 100_000 })) |text| {
        a.free(text);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(Error.ProcessingLimitExceeded, err);
    var literal = [_]json.Member{ .{ .k = "@value", .v = .{ .str = "" } }, .{ .k = "@language", .v = .{ .str = tag } } };
    @memset(strings, .{ .obj = &literal });
    if (toNQuads(a, .{ .obj = members[1..] }, .{ .max_operations = 100_000 })) |text| {
        a.free(text);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(Error.ProcessingLimitExceeded, err);

    // An ordinary tag costs next to nothing.
    context[0].v = .{ .str = "en" };
    @memset(strings, .{ .str = "" });
    a.free(try toNQuads(a, .{ .obj = &members }, .{ .max_operations = 100_000 }));
}

test "SONNY-8483: a frame accounts for the values it skips" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const numbers = try arena.allocator().alloc(json.Value, 10_000);
    @memset(numbers, .{ .bool = true });
    var input = [_]json.Member{.{ .k = "http://a/p", .v = .{ .arr = numbers } }};
    var empty = [_]json.Member{};
    var frame_members = [_]json.Member{.{ .k = "http://a/p", .v = .{ .obj = &empty } }};

    // Enough to expand the document, but not to look at its values as well
    const options: Options = .{ .max_operations = 15_000 };
    freeValue(a, try expand(a, .{ .obj = &input }, options));
    if (frame(a, .{ .obj = &input }, .{ .obj = &frame_members }, options)) |framed| {
        freeValue(a, framed);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(Error.ProcessingLimitExceeded, err);
}

test "SONNY-8483: a label from a context does not name another node" {
    try std.testing.expectError(Error.NQuadsUnsupported, expectNQuads(
        \\{"@context":{"x":{"@id":"_:b","@prefix":true}},"http://p":[{"http://q":"new"},{"@id":"x:1","http://q":"named"}]}
    , null));
    try expectNQuads(
        \\{"@context":{"T":"_:b0"},"@type":"T"}
    , "_:b1 <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> _:b0 .\n");
}

fn relativeLoader(url: []const u8) ?json.Value {
    const documents = struct {
        var outer = [_]json.Member{.{ .k = "@context", .v = .{ .arr = &outer_parts } }};
        var outer_parts = [_]json.Value{ .{ .str = "inner" }, .{ .obj = &import } };
        var import = [_]json.Member{.{ .k = "@import", .v = .{ .str = "../c/imported" } }};
        var inner = [_]json.Member{.{ .k = "@context", .v = .{ .obj = &inner_terms } }};
        var inner_terms = [_]json.Member{.{ .k = "a", .v = .{ .str = "http://t/a" } }};
        var imported = [_]json.Member{.{ .k = "@context", .v = .{ .obj = &imported_terms } }};
        var imported_terms = [_]json.Member{.{ .k = "b", .v = .{ .str = "http://t/b" } }};
        var loop = [_]json.Member{.{ .k = "@context", .v = .{ .str = "./loop" } }};
    };
    const known = [_]struct { []const u8, []json.Member }{
        .{ "http://h/d/outer", &documents.outer },
        .{ "http://h/d/inner", &documents.inner },
        .{ "http://h/c/imported", &documents.imported },
        .{ "http://h/d/loop", &documents.loop },
    };
    for (known) |entry| if (std.mem.eql(u8, url, entry[0])) return .{ .obj = entry[1] };
    return null;
}

test "SONNY-8483: a relative context URL is resolved against its document" {
    const options: Options = .{ .base = "http://h/x/doc", .document_loader = relativeLoader };
    const want = "{\"http://t/a\":1,\"http://t/b\":2}";
    try expectOutput(.expand, "{\"@context\":\"../d/outer\",\"a\":1,\"b\":2}", "null", options, want);
    try expectOutput(.expand, "{\"@context\":\"http://h/d/outer\",\"a\":1,\"b\":2}", "null", .{ .document_loader = relativeLoader }, want);
    // `@base` is for the identifiers of the document.
    try expectOutput(.expand, "{\"@context\":[{\"@base\":\"http://other/\"},\"../d/outer\"],\"a\":1,\"b\":2}", "null", options, want);
    try std.testing.expectError(Error.RecursiveContext, expectOutput(.expand, "{\"@context\":\"/d/loop\"}", "null", options, ""));
    // Nothing to resolve it against
    for ([_][]const u8{ "{\"@context\":\"d/outer\"}", "{\"@context\":{\"@import\":\"d/outer\"}}" }) |document| {
        try std.testing.expectError(Error.InvalidIri, expectOutput(.expand, document, "null", .{ .document_loader = relativeLoader }, ""));
    }
}

test "SONNY-8483: a context value of the wrong type is an error" {
    const contexts = [_][]const u8{
        "{\"@vocab\":1}",                                      "{\"@vocab\":{}}",
        "{\"@vocab\":false}",                                  "{\"@base\":1}",
        "{\"@base\":[\"http://b/\"]}",                         "{\"@language\":true}",
        "{\"@language\":[\"en\"]}",                            "{\"@direction\":1}",
        "{\"@direction\":\"up\"}",                             "1",
        "[{},true]",                                           "{\"a\":1}",
        "{\"a\":[\"http://a\"]}",                              "{\"a\":{\"@id\":1}}",
        "{\"a\":{\"@id\":\"http://a\",\"@type\":1}}",          "{\"a\":{\"@id\":\"http://a\",\"@type\":null}}",
        "{\"a\":{\"@id\":\"http://a\",\"@language\":1}}",      "{\"a\":{\"@id\":\"http://a\",\"@direction\":\"up\"}}",
        "{\"a\":{\"@id\":\"http://a\",\"@prefix\":\"true\"}}",
    };
    for (contexts) |context| {
        errdefer std.debug.print("context: {s}\n", .{context});
        if (expandTermA(context)) return error.TestExpectedError else |e| try std.testing.expectEqual(Error.ExpansionUnsupported, e);
    }
    // Null removes what was set.
    try expandTermA("[{\"@vocab\":null,\"@base\":null,\"@language\":null,\"@direction\":null},null,{\"a\":null}]");
    try expandTermA("{\"a\":{\"@id\":null,\"@language\":null,\"@direction\":null}}");
}

test "SONNY-8483: members that are neither a term nor an IRI are dropped" {
    const cases = [_]struct { document: []const u8, want: []const u8 }{
        .{ .document = "{\"@id\":\"http://a\",\"p\":{\"http://q\":1},\"http://q\":2}", .want = "{\"@id\":\"http://a\",\"http://q\":2}" },
        // Not even looked at
        .{ .document = "{\"p\":{\"@unknown\":1}}", .want = "{}" },
        .{ .document = "{\"\":1,\"a/b\":2,\"_:c\":3,\"urn:d\":4}", .want = "{\"_:c\":3,\"urn:d\":4}" },
        // A vocabulary or a term that gives no IRI
        .{ .document = "{\"@context\":{\"@vocab\":\"v/\",\"q\":\"r\"},\"p\":1,\"q\":2}", .want = "{}" },
        .{ .document = "{\"http://p\":{\"@value\":\"x\",\"note\":1}}", .want = "{\"http://p\":{\"@value\":\"x\"}}" },
        .{ .document = "{\"http://p\":{\"@list\":[1],\"note\":1}}", .want = "{\"http://p\":{\"@list\":[1]}}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("document: {s}\n", .{case.document});
        try expectOutput(.expand, case.document, "null", .{}, case.want);
    }
    try expectOutput(.compact, "{\"p\":1,\"http://q\":2}", "{\"p\":\"http://p\"}", .{}, "{\"http://q\":2}");
}

test "SONNY-8483: the output does not depend on the order of a map" {
    const a = std.testing.allocator;
    // Of several terms or prefixes, the shortest, then the first in the alphabet
    try expectOutput(.compact, "{\"http://s/n\":1}",
        \\{"title":"http://s/n","named":"http://s/n","name":"http://s/n","nama":"http://s/n","label":"http://s/m","namb":"http://s/n"}
    , .{}, "{\"nama\":1}");
    try expectOutput(.compact, "{\"http://s/a/n\":1,\"@id\":\"http://s/a/n\"}",
        \\{"sb":"http://s/a/","sa":"http://s/a/","sc":"http://s/a/","s":"http://s/","longer":"http://s/a/","sd":"http://s/a/"}
    , .{}, "{\"sa:n\":1,\"@id\":\"sa:n\"}");

    // Nodes are sorted by their identifiers.
    var input: std.Io.Writer.Allocating = .init(a);
    defer input.deinit();
    var want: std.Io.Writer.Allocating = .init(a);
    defer want.deinit();
    try input.writer.writeByte('[');
    try want.writer.writeAll("{\"@graph\":[");
    for (0..40) |i| {
        const comma = if (i > 0) "," else "";
        try input.writer.print("{s}{{\"@id\":\"http://a/{d}\",\"http://p\":{d}}}", .{ comma, 10 + i * 7 % 40, i });
        try want.writer.print("{s}{{\"@id\":\"http://a/{d}\",\"http://p\":{d}}}", .{ comma, 10 + i, i * 23 % 40 });
    }
    try input.writer.writeByte(']');
    try want.writer.writeAll("]}");
    try expectOutput(.flatten, input.written(), "null", .{}, want.written());
}

test "SONNY-8483: compaction accounts for every prefix it tries" {
    const a = std.testing.allocator;
    var context: std.Io.Writer.Allocating = .init(a);
    defer context.deinit();
    var document: std.Io.Writer.Allocating = .init(a);
    defer document.deinit();
    // No prefix can shorten these names: `p0://0` is an IRI itself.
    for (0..300) |i| {
        const start: u8 = if (i == 0) '{' else ',';
        try context.writer.print("{c}\"p{d}\":\"http://x/\"", .{ start, i });
        try document.writer.print("{c}\"http://x///{d}\":1", .{ start, i });
    }
    try context.writer.writeByte('}');
    try document.writer.writeByte('}');
    var err = json.ParseError.init();
    var ctx = try json.parse(a, context.written(), .{}, &err);
    defer ctx.deinit();
    var doc = try json.parse(a, document.written(), .{}, &err);
    defer doc.deinit();
    try std.testing.expectError(Error.ProcessingLimitExceeded, compact(a, doc.root, ctx.root, .{ .max_operations = 50_000 }));
    freeValue(a, try compact(a, doc.root, ctx.root, .{}));
}

test "SONNY-8483: compaction does not use names that change a value" {
    const a = std.testing.allocator;
    const document = "{\"http://e/p\":\"x\",\"@type\":\"http://e/p\"}";
    for ([_]struct { []const u8, ?[]const u8 }{
        // As a compact IRI: with another prefix, or else as an IRI
        .{ "{\"ex\":\"http://e/\",\"ex:p\":{\"@id\":\"http://e/p\",\"@container\":\"@list\"}}", "{\"http://e/p\":\"x\",\"@type\":\"ex:p\"}" },
        .{ "{\"ex\":\"http://e/\",\"ex:p\":{\"@id\":\"http://e/p\",\"@type\":\"@json\"}}", "{\"http://e/p\":\"x\",\"@type\":\"ex:p\"}" },
        .{ "{\"ex\":\"http://e/\",\"ey\":\"http://e/\",\"ex:p\":{\"@id\":\"http://e/p\",\"@container\":\"@list\"}}", "{\"ey:p\":\"x\",\"@type\":\"ex:p\"}" },
        // As an IRI
        .{ "{\"http://e/p\":{\"@id\":\"http://e/p\",\"@container\":\"@list\"}}", null },
        .{ "{\"http://e/p\":{\"@id\":\"http://e/p\",\"@container\":\"@list\"},\"ex\":\"http://e/\"}", "{\"ex:p\":\"x\",\"@type\":\"ex:p\"}" },
        // A term that gives its values a type is known to change them.
        .{ "{\"ex\":\"http://e/\",\"ex:p\":{\"@id\":\"http://e/p\",\"@type\":\"@id\"}}", "{\"ex:p\":{\"@value\":\"x\"},\"@type\":\"ex:p\"}" },
    }) |case| {
        const context, const want = case;
        errdefer std.debug.print("context: {s}\n", .{context});
        var err = json.ParseError.init();
        var doc = try json.parse(a, document, .{}, &err);
        defer doc.deinit();
        var ctx = try json.parse(a, context, .{}, &err);
        defer ctx.deinit();
        const compacted = compact(a, doc.root, ctx.root, .{}) catch |e| {
            try std.testing.expectEqual(Error.ExpansionUnsupported, e);
            try std.testing.expectEqual(null, want);
            continue;
        };
        defer freeValue(a, compacted);

        // Read with the context, the output means the same as the document.
        const text = try json.stringify(a, compacted);
        defer a.free(text);
        const with_context = try std.fmt.allocPrint(a, "{{\"@context\":{s},{s}", .{ context, text[1..] });
        defer a.free(with_context);
        const meaning = if (std.mem.indexOf(u8, text, "@value") != null)
            "{\"http://e/p\":{\"@value\":\"x\"},\"@type\":\"http://e/p\"}"
        else
            document;
        try expectOutput(.expand, with_context, "null", .{}, meaning);
        try std.testing.expectEqualStrings(want orelse return error.TestUnexpectedResult, text);
    }
}

test "SONNY-8483: a frame selects nodes by their identifiers and types" {
    const nodes =
        \\[{"@id":"http://a","http://p":1},{"@id":"http://b","@type":["http://A","http://B"],"http://p":2},{"@type":"http://B","http://p":3}]
    ;
    for ([_][2][]const u8{
        .{ "{\"@id\":\"http://a\",\"http://p\":{}}", "[{\"@id\":\"http://a\",\"http://p\":1}]" },
        .{ "{\"@id\":[\"http://b\",\"http://c\"]}", "[{\"@id\":\"http://b\"}]" },
        .{ "{\"@id\":\"http://c\",\"http://p\":{}}", "[]" },
        .{ "{\"@type\":\"http://A\",\"http://p\":{}}", "[{\"@type\":[\"http://A\",\"http://B\"],\"http://p\":2}]" },
        .{ "{\"@type\":[\"http://C\",\"http://B\"],\"http://p\":{}}", "[{\"@type\":[\"http://A\",\"http://B\"],\"http://p\":2},{\"@type\":\"http://B\",\"http://p\":3}]" },
        .{ "{\"@type\":\"http://C\"}", "[]" },
        // Both
        .{ "{\"@id\":\"http://b\",\"@type\":\"http://A\"}", "[{\"@id\":\"http://b\",\"@type\":[\"http://A\",\"http://B\"]}]" },
        .{ "{\"@id\":\"http://a\",\"@type\":\"http://A\"}", "[]" },
        // Anything
        .{ "{\"@id\":{},\"@type\":{}}", "[{\"@id\":\"http://a\"},{\"@id\":\"http://b\",\"@type\":[\"http://A\",\"http://B\"]},{\"@type\":\"http://B\"}]" },
        // None
        .{ "{\"@type\":[],\"http://p\":{}}", "[{\"http://p\":1}]" },
    }) |case| {
        errdefer std.debug.print("frame: {s}\n", .{case[0]});
        try expectOutput(.frame, nodes, case[0], .{}, case[1]);
    }
}

test "SONNY-8483: N-Quads integers whose digits are not normalized" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, i32, []const u8 }{
        .{ "0", -5, "0" },
        .{ "000", -1, "0" },
        .{ "0", 20, "0" },
        .{ "1200", -2, "12" },
        .{ "0012", 3, "12000" },
        .{ "5", 0, "5" },
    }) |case| {
        const digits, const exp10, const want = case;
        for ([_]i8{ 1, -1 }) |sign| {
            var members = [_]json.Member{
                .{ .k = "@id", .v = .{ .str = "http://a" } },
                .{ .k = "http://p", .v = .{ .num = .{ .lexeme = digits, .sign = sign, .digits = digits, .exp10 = exp10 } } },
            };
            const text = try toNQuads(a, .{ .obj = &members }, .{});
            defer a.free(text);
            const minus = if (sign < 0 and !std.mem.eql(u8, want, "0")) "-" else "";
            const quad = try std.fmt.allocPrint(a, "<http://a> <http://p> \"{s}{s}\"^^<http://www.w3.org/2001/XMLSchema#integer> .\n", .{ minus, want });
            defer a.free(quad);
            try std.testing.expectEqualStrings(quad, text);
        }
    }
}
