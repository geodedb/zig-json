// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! JSON Schema Draft 2020-12 Validator
//!
//! Implements JSON Schema compilation and validation with support for:
//! - All Core vocabulary keywords ($id, $ref, $anchor, $dynamicRef, $defs)
//! - All Applicator vocabulary keywords (allOf, anyOf, oneOf, not, if/then/else)
//! - All Validation vocabulary keywords (type, const, enum, numeric, string, array, object)
//! - Unevaluated vocabulary keywords (unevaluatedItems, unevaluatedProperties)

const std = @import("std");
const string_map = @import("string_map.zig");
const format_mod = @import("format.zig");
const json = @import("json.zig");
const pointer = @import("pointer.zig");
const regex_mod = @import("regex_ecma262.zig");
const number_mod = @import("number.zig");
const unicode = @import("unicode.zig");
const uri_mod = @import("uri");
const value_compare = @import("value_compare.zig");

const Value = json.Value;
const Number = json.Number;
const Member = json.Member;
const Document = json.Document;
const ErrorCode = json.ErrorCode;
const ParseError = json.ParseError;
const SchemaOptions = json.SchemaOptions;
const Resolver = json.Resolver;
const CompiledSchema = json.CompiledSchema;
const ValidationError = json.ValidationError;
const ValidationReport = json.ValidationReport;

/// Defense-in-depth structural recursion cap for schema compilation and
/// validation. This is SEPARATE from the `$ref`-traversal depth (bounded by
/// `SchemaOptions.max_ref_depth`): it bounds how deep the *structural* keyword
/// nesting (`properties`/`items`/`allOf`/`anyOf`/`$defs`/...) may recurse.
///
/// For schemas produced by `json.parse` this can never be hit -- the parser
/// caps JSON nesting at `max_depth` (256 by default), and a schema's structural
/// depth is bounded by its parsed nesting depth. The cap exists only to keep a
/// caller that hand-builds a pathologically deep schema `Document`/`Value` tree
/// (or a deeply nested instance) from overflowing the native stack: such input
/// now returns a clean error (`.SchemaLimit` at compile time, a fail-closed
/// validation error at validate time) instead of crashing.
///
/// It is intentionally generous (>= the parser's default `max_depth=256`) so it
/// NEVER affects real, parsed schemas. Kept as a module constant rather than a
/// `SchemaOptions` field to avoid changing the shared `json.SchemaOptions` ABI.
///
/// On x86-64, this many levels take about 2.5 MiB of stack in ReleaseSafe and
/// 7.5 MiB in Debug, to compile or to validate.
const max_schema_depth: u16 = 512;

pub const SchemaNode = struct {
    location: []const u8,
    /// The resolved base URI for this schema (from nearest $id ancestor)
    base_uri: []const u8 = "",
    id: ?[]const u8 = null,
    anchor: ?[]const u8 = null,
    dynamic_anchor: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    dynamic_ref: ?[]const u8 = null,
    /// What the node was compiled from. Only valid during `compile`
    source: Value = .null,
    /// The schemas that `ref` and `dynamic_ref` lead to, set by `compile`
    ref_node: ?*const SchemaNode = null,
    dynamic_ref_node: ?*const SchemaNode = null,
    /// The name of the $dynamicAnchor at `dynamic_ref_node`, if `dynamic_ref`
    /// uses it: the dynamic scope then has a say in where it leads.
    dynamic_ref_anchor: ?[]const u8 = null,
    /// The nearest ancestor with an $id, or else the root
    resource: ?*const SchemaNode = null,
    /// The number of the document it is from, see `CompileLimits.documents`
    document: u32 = 0,
    /// The nodes of a resource with a $dynamicAnchor, by name
    dynamic_anchors: string_map.MapUnmanaged(*const SchemaNode) = .empty,

    schema_type: ?std.EnumSet(TypeName) = null,
    const_val: ?Value = null,
    enum_vals: ?[]Value = null,

    // Finding the parts of a number takes time linear in its length.
    minimum: ?number_mod.Parts = null,
    maximum: ?number_mod.Parts = null,
    exclusive_minimum: ?number_mod.Parts = null,
    exclusive_maximum: ?number_mod.Parts = null,
    multiple_of: ?number_mod.Parts = null,

    min_length: ?u64 = null,
    max_length: ?u64 = null,
    pattern: ?*regex_mod.Regex = null,
    format: ?[]const u8 = null,

    min_items: ?u64 = null,
    max_items: ?u64 = null,
    unique_items: bool = false,
    items: ?*SchemaNode = null,
    prefix_items: ?[]*SchemaNode = null,
    contains: ?*SchemaNode = null,
    min_contains: ?u64 = null,
    max_contains: ?u64 = null,

    min_properties: ?u64 = null,
    max_properties: ?u64 = null,
    required: ?[]const []const u8 = null,
    properties: ?string_map.OrderedMap(*SchemaNode) = null,
    pattern_properties: ?[]PatternProperty = null,
    additional_properties: ?*SchemaNode = null,
    property_names: ?*SchemaNode = null,
    dependent_required: ?string_map.Map([]const []const u8) = null,
    dependent_schemas: ?string_map.OrderedMap(*SchemaNode) = null,

    all_of: ?[]*SchemaNode = null,
    any_of: ?[]*SchemaNode = null,
    one_of: ?[]*SchemaNode = null,
    not: ?*SchemaNode = null,
    if_schema: ?*SchemaNode = null,
    then_schema: ?*SchemaNode = null,
    else_schema: ?*SchemaNode = null,

    unevaluated_items: ?*SchemaNode = null,
    unevaluated_properties: ?*SchemaNode = null,

    defs: ?string_map.OrderedMap(*SchemaNode) = null,
    /// The former name of `$defs`, which draft 2020-12 still reserves for it
    definitions: ?string_map.OrderedMap(*SchemaNode) = null,

    is_bool_schema: bool = false,
    bool_value: bool = true,
};

const TypeName = enum { null, boolean, string, array, object, number, integer };

const PatternProperty = struct {
    pattern: *regex_mod.Regex,
    schema: *SchemaNode,
};

const CompileError = error{ JsonParse, OutOfMemory };

/// The schema to compile, or an external one
const SchemaDocument = struct {
    root: *SchemaNode,
    /// The documents that this one refers to
    refs: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// The documents that `refs` lead to, this one included. Null until needed
    reach: ?std.DynamicBitSetUnmanaged = null,
};

/// What one `compile` may still use, for all of its schemas together.
const CompileLimits = struct {
    /// For memory that is not part of the compiled schema
    scratch: std.mem.Allocator,
    /// What is left of `max_schema_bytes`
    bytes: usize,
    /// What is left of `max_schema_work`
    work: u64,
    /// What is left of `max_external_schemas`
    external: u32,
    opts: SchemaOptions,
    /// The schema to compile, and the external schemas in the order in which
    /// they were fetched
    documents: std.ArrayList(SchemaDocument) = .empty,
    /// The documents that contain a schema with a URI but were not fetched from
    /// it
    embedded: string_map.MapUnmanaged(std.ArrayList(u32)) = .empty,

    /// Whether a reference in document `from` may lead to a schema that others
    /// only contain: `from` is one of them, or refers to one of them, directly
    /// or not. Otherwise, one external schema could speak for another.
    fn mayUse(self: *CompileLimits, a: std.mem.Allocator, from: u32, uri: []const u8, err: *ParseError) CompileError!bool {
        const owners = self.embedded.get(uri) orelse return false;
        const count = self.documents.items.len;
        const document = &self.documents.items[from];
        if (document.reach == null) {
            var reach: std.DynamicBitSetUnmanaged = try .initEmpty(a, count);
            var found: std.ArrayList(u32) = .empty;
            try self.spend(count, err);
            try found.append(a, from);
            reach.set(from);
            var next: usize = 0;
            while (next < found.items.len) : (next += 1) {
                const refs = self.documents.items[found.items[next]].refs.keys();
                try self.spend(refs.len, err);
                for (refs) |ref| if (!reach.isSet(ref)) {
                    reach.set(ref);
                    try found.append(a, ref);
                };
            }
            document.reach = reach;
        }
        try self.spend(owners.items.len, err);
        return for (owners.items) |owner| {
            if (document.reach.?.isSet(owner)) break true;
        } else false;
    }

    /// Account for `n` units of work before doing it.
    fn spend(self: *CompileLimits, n: u64, err: *ParseError) error{JsonParse}!void {
        if (n > self.work) return schemaLimit(err);
        self.work -= n;
    }

    /// Account for the size of a schema.
    fn spendBytes(self: *CompileLimits, n: usize, err: *ParseError) error{JsonParse}!void {
        if (n > self.bytes) return schemaLimit(err);
        self.bytes -= n;
    }

    /// Account for the size `v` has as JSON text, brackets, quotes and commas
    /// included. Escapes are not.
    fn spendValue(self: *CompileLimits, v: Value, depth: u16, err: *ParseError) error{JsonParse}!void {
        // A level of a schema takes up to two of its document, as in
        // {"properties":{"a":{}}}. More than that is a deep constant.
        if (depth > 4 * max_schema_depth) return schemaLimit(err);
        switch (v) {
            .null, .bool => try self.spendBytes(4, err),
            .num => |n| try self.spendBytes(n.digits.len, err),
            .str => |str| try self.spendBytes(str.len + 2, err),
            .arr => |items| {
                try self.spendBytes(@max(items.len + 1, 2), err);
                for (items) |item| try self.spendValue(item, depth + 1, err);
            },
            .obj => |obj| {
                try self.spendBytes(@max(obj.len + 1, 2), err);
                for (obj) |m| {
                    try self.spendBytes(m.k.len + 3, err);
                    try self.spendValue(m.v, depth + 1, err);
                }
            },
        }
    }
};

fn schemaLimit(err: *ParseError) error{JsonParse} {
    err.* = .{ .code = .SchemaLimit, .line = 1, .col = 1, .offset = 0 };
    return error.JsonParse;
}

/// A copy of `v`, whose size `spendValue` has accepted. The caller of `compile`
/// can free the document.
fn copyValue(a: std.mem.Allocator, v: Value, limits: *CompileLimits, err: *ParseError) CompileError!Value {
    try limits.spend(@sizeOf(Member) / 4, err);
    switch (v) {
        .null, .bool => return v,
        .num => |n| {
            const digits = try a.dupe(u8, n.digits);
            // Nothing reads the original text.
            return .{ .num = .{ .lexeme = digits, .sign = n.sign, .digits = digits, .exp10 = n.exp10 } };
        },
        .str => |str| return .{ .str = try a.dupe(u8, str) },
        .arr => |items| {
            const copy = try a.alloc(Value, items.len);
            for (copy, items) |*to, item| to.* = try copyValue(a, item, limits, err);
            return .{ .arr = copy };
        },
        .obj => |obj| {
            const copy = try a.alloc(Member, obj.len);
            for (copy, obj) |*to, m| to.* = .{ .k = try a.dupe(u8, m.k), .v = try copyValue(a, m.v, limits, err) };
            return .{ .obj = copy };
        },
    }
}

/// Return only `error.OutOfMemory` to the caller. Every other error leaves a
/// `$ref` unresolved, which `checkRef` reports.
fn propagateOom(e: anyerror) error{OutOfMemory}!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
}

/// The result does not refer to `doc`.
///
/// A reference that resolves to no schema fails with `error.JsonParse` and
/// `ErrorCode.RefUnresolved` in `err`, whether or not validation would reach it.
/// That includes a remote schema the resolver cannot supply and a pointer to a
/// place that is not a schema of draft 2020-12.
pub fn compile(a: std.mem.Allocator, doc: *const Document, opts: SchemaOptions, resolver: ?Resolver, err: *ParseError) !CompiledSchema {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var limits: CompileLimits = .{ .scratch = a, .bytes = opts.max_schema_bytes, .work = opts.max_schema_work, .external = opts.max_external_schemas, .opts = opts };
    try limits.spendValue(doc.root, 0, err);
    const root = try compileNode(alloc, try copyValue(alloc, doc.root, &limits, err), "", &limits, err, 0);

    var anchors = string_map.Map(*SchemaNode).init(alloc);
    var dynamic_anchors = string_map.Map(*SchemaNode).init(alloc);
    var id_registry = string_map.Map(*SchemaNode).init(alloc);

    // Without an $id, the schema is known by the empty URI only.
    try id_registry.put("", root);

    // Collect anchors and $id values with base URI context
    try limits.documents.append(alloc, .{ .root = root });
    try collectIdentifiers(root, alloc, "", root, &limits, err, &anchors, &dynamic_anchors, &id_registry);

    // Fetch external schemas if there is a resolver. The schema itself answers
    // for its own URIs. One that an external schema contains is fetched all the
    // same, so that it cannot take the place of the real one.
    var fetched = string_map.Map(?u32).init(alloc);
    var own = id_registry.keyIterator();
    while (own.next()) |uri| try fetched.put(uri.*, 0);
    if (resolver) |r| {
        // A chain of schemas must not become a chain of calls.
        var next: usize = 0;
        while (next < limits.documents.items.len) : (next += 1) {
            try resolveExternalRefs(limits.documents.items[next].root, alloc, r, &limits, err, &anchors, &dynamic_anchors, &id_registry, &fetched);
        }
    }

    // Every identifier is known now, so a reference that does not resolve never will.
    for (limits.documents.items) |document| {
        try resolveExternalRefs(document.root, alloc, null, &limits, err, &anchors, &dynamic_anchors, &id_registry, &fetched);
    }

    return .{
        .arena = arena,
        .root = root,
        .base_uri = "",
        .anchors = anchors,
        .dynamic_anchors = dynamic_anchors,
        .id_registry = id_registry,
        .resolver = resolver,
        .opts = opts,
    };
}

/// Resolve a single external ref
fn resolveExternalRef(
    alloc: std.mem.Allocator,
    ref: []const u8,
    node: *const SchemaNode,
    resolver: Resolver,
    limits: *CompileLimits,
    err: *ParseError,
    anchors: *string_map.Map(*SchemaNode),
    dynamic_anchors: *string_map.Map(*SchemaNode),
    id_registry: *string_map.Map(*SchemaNode),
    fetched: *string_map.Map(?u32),
) CompileError!void {
    try limits.spend(ref.len + node.base_uri.len, err);
    const resolved_ref = try resolveRefUri(alloc, ref, node.base_uri) orelse return;
    defer alloc.free(resolved_ref);

    // Extract base URI (without fragment)
    const uri = if (std.mem.indexOf(u8, resolved_ref, "#")) |pos| resolved_ref[0..pos] else resolved_ref;

    // Skip if already fetched
    if (uri.len == 0) return;
    if (fetched.get(uri)) |known| {
        if (known) |document| try limits.documents.items[node.document].refs.put(alloc, document, {});
        return;
    }

    if (limits.external == 0) return schemaLimit(err);
    limits.external -= 1;

    // Mark as fetched to prevent infinite loops. The nodes keep this URI as
    // their base.
    const uri_base = try alloc.dupe(u8, uri);
    try fetched.put(uri_base, null);

    // Try to resolve using the resolver. Only a schema that does not exist can
    // be one that another schema contains.
    const schema_json = resolver.resolve(resolver.ctx, uri_base, alloc) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => return,
        else => {
            err.* = .{ .code = .ResolverFailed, .line = 1, .col = 1, .offset = 0 };
            return error.JsonParse;
        },
    };

    // Parse the fetched JSON
    try limits.spendBytes(schema_json.len, err);
    var parse_err = json.ParseError.init();
    const ext_doc = json.parse(alloc, schema_json, .{}, &parse_err) catch |e| {
        try propagateOom(e);
        return unresolvedRef(err);
    };

    // Compile the external schema. One that does not compile fails the whole
    // compilation.
    const ext_root = try compileNode(alloc, ext_doc.root, "", limits, err, 0);

    // External refs in the fetched schema come later
    const number: u32 = @intCast(limits.documents.items.len);
    try limits.documents.append(alloc, .{ .root = ext_root });
    try limits.documents.items[node.document].refs.put(alloc, number, {});
    try fetched.put(uri_base, number);

    // Collect identifiers from the external schema. It answers to the URI it
    // was fetched from, whatever its own $id says.
    ext_root.document = number;
    try register(id_registry, uri_base, ext_root, limits, err);
    try collectIdentifiers(ext_root, alloc, uri_base, ext_root, limits, err, anchors, dynamic_anchors, id_registry);
}

/// Resolve external $refs by fetching and compiling external schemas. Without a
/// resolver, find the schema that every reference leads to.
fn resolveExternalRefs(
    node: *SchemaNode,
    alloc: std.mem.Allocator,
    resolver: ?Resolver,
    limits: *CompileLimits,
    err: *ParseError,
    anchors: *string_map.Map(*SchemaNode),
    dynamic_anchors: *string_map.Map(*SchemaNode),
    id_registry: *string_map.Map(*SchemaNode),
    fetched: *string_map.Map(?u32),
) CompileError!void {
    if (resolver) |r| {
        for ([_]?[]const u8{ node.ref, node.dynamic_ref }) |maybe_ref| {
            const ref = maybe_ref orelse continue;
            // Skip fragment-only refs
            if (ref.len > 0 and ref[0] != '#') {
                try resolveExternalRef(alloc, ref, node, r, limits, err, anchors, dynamic_anchors, id_registry, fetched);
            }
        }
    } else {
        const known: CompiledSchema = .{
            .arena = undefined, // not used to resolve
            .root = undefined,
            .base_uri = "",
            .anchors = anchors.*,
            .dynamic_anchors = dynamic_anchors.*,
            .id_registry = id_registry.*,
        };
        if (node.ref) |ref| {
            node.ref_node = try resolveRef(alloc, &known, fetched, ref, node, limits, err) orelse return unresolvedRef(err);
        }
        if (node.dynamic_ref) |ref| {
            const target = try resolveRef(alloc, &known, fetched, ref, node, limits, err) orelse return unresolvedRef(err);
            node.dynamic_ref_node = target;
            if (target.dynamic_anchor) |name| {
                const frag_pos = std.mem.indexOfScalar(u8, ref, '#') orelse ref.len;
                if (std.mem.eql(u8, ref[@min(frag_pos + 1, ref.len)..], name)) node.dynamic_ref_anchor = name;
            }
        }
    }

    try visitChildren(node, resolveExternalRefs, .{ alloc, resolver, limits, err, anchors, dynamic_anchors, id_registry, fetched });
}

/// Call `visit` with every subschema of `node`, followed by `args`. The type of
/// a field tells whether it holds subschemas, so that no keyword is left out.
fn visitChildren(node: *const SchemaNode, comptime visit: anytype, args: anytype) CompileError!void {
    inline for (@typeInfo(SchemaNode).@"struct".fields) |field| {
        const value = @field(node, field.name);
        switch (field.type) {
            ?*SchemaNode => if (value) |child| try @call(.auto, visit, .{child} ++ args),
            ?[]*SchemaNode => for (value orelse &.{}) |child| try @call(.auto, visit, .{child} ++ args),
            ?[]PatternProperty => for (value orelse &.{}) |pp| try @call(.auto, visit, .{pp.schema} ++ args),
            ?string_map.OrderedMap(*SchemaNode) => if (value) |children| {
                for (children.values()) |child| try @call(.auto, visit, .{child} ++ args);
            },
            else => {},
        }
    }
}

/// Collect $id, $anchor, and $dynamicAnchor values with proper base URI resolution
fn collectIdentifiers(
    node: *SchemaNode,
    alloc: std.mem.Allocator,
    base_uri: []const u8,
    resource: *SchemaNode,
    limits: *CompileLimits,
    err: *ParseError,
    anchors: *string_map.Map(*SchemaNode),
    dynamic_anchors: *string_map.Map(*SchemaNode),
    id_registry: *string_map.Map(*SchemaNode),
) CompileError!void {
    node.document = resource.document;

    // Determine the new base URI for this node
    var current_base = base_uri;
    var current_resource = resource;
    if (node.id) |id| {
        // Resolve $id against current base URI. An empty fragment is allowed and
        // means the same as none.
        try limits.spend(base_uri.len + id.len, err);
        const resolved_id = try resolveIdUri(alloc, base_uri, if (std.mem.endsWith(u8, id, "#")) id[0 .. id.len - 1] else id);
        current_base = resolved_id;
        current_resource = node;
        try register(id_registry, resolved_id, node, limits, err);
        const owners = try limits.embedded.getOrPut(alloc, resolved_id);
        if (!owners.found_existing) owners.value_ptr.* = .empty;
        if (owners.value_ptr.getLastOrNull() != node.document) try owners.value_ptr.append(alloc, node.document);
    }

    // Store the base URI in the node for $ref resolution
    node.base_uri = current_base;
    node.resource = current_resource;

    // Register anchors with their full URI (base + #anchor)
    if (node.anchor) |anch| {
        try limits.spend((current_base.len + anch.len) / 4, err);
        // Only the full URI form identifies an anchor: another resource may use
        // the same name. The base URI can be empty.
        const full_anchor = try std.fmt.allocPrint(alloc, "{s}#{s}", .{ current_base, anch });
        if (dynamic_anchors.get(full_anchor)) |other| try expectSame(other, node, limits, err);
        try register(anchors, full_anchor, node, limits, err);
    }
    if (node.dynamic_anchor) |danch| {
        try limits.spend((current_base.len + danch.len) / 4, err);
        const full_anchor = try std.fmt.allocPrint(alloc, "{s}#{s}", .{ current_base, danch });
        try register(dynamic_anchors, full_anchor, node, limits, err);
        // Both kinds of anchor share their names.
        if (anchors.get(full_anchor)) |other| try expectSame(other, node, limits, err);
        try current_resource.dynamic_anchors.put(alloc, danch, node);
    }

    // Recurse into child schemas with updated base URI
    try visitChildren(node, collectIdentifiers, .{ alloc, current_base, current_resource, limits, err, anchors, dynamic_anchors, id_registry });
}

/// Make `uri` lead to `node`, or to an equal schema that has it already. A
/// schema in which it leads to another one is invalid: neither may take the
/// place of the other.
fn register(registry: *string_map.Map(*SchemaNode), uri: []const u8, node: *SchemaNode, limits: *CompileLimits, err: *ParseError) CompileError!void {
    const entry = try registry.getOrPut(uri);
    if (entry.found_existing) return expectSame(entry.value_ptr.*, node, limits, err);
    entry.value_ptr.* = node;
}

/// Fail unless `a` and `b`, which have the same URI, are the same schema, as
/// when two external schemas contain a third one.
fn expectSame(a: *const SchemaNode, b: *const SchemaNode, limits: *CompileLimits, err: *ParseError) CompileError!void {
    if (a == b) return;
    const Budget = struct {
        limits: *CompileLimits,
        err: *ParseError,

        pub fn step(self: *@This(), n: u64) error{JsonParse}!void {
            return self.limits.spend(n *| 4, self.err);
        }
    };
    var budget: Budget = .{ .limits = limits, .err = err };
    if (!try value_compare.eql(&budget, a.source, b.source)) return invalidSchema(err);
}

/// Resolve a $id URI against a base URI
fn resolveIdUri(alloc: std.mem.Allocator, base: []const u8, id: []const u8) ![]const u8 {
    // If id is absolute (has scheme), use it as-is
    const parsed_id = uri_mod.parse(id) catch return try alloc.dupe(u8, id);
    if (parsed_id.scheme != null) {
        return try alloc.dupe(u8, id);
    }

    // If no base, use id as-is
    if (base.len == 0) {
        return try alloc.dupe(u8, id);
    }

    // Resolve relative id against base
    const parsed_base = uri_mod.parse(base) catch return try alloc.dupe(u8, id);
    var resolved = uri_mod.resolve(alloc, parsed_base, parsed_id) catch |e| {
        try propagateOom(e);
        return try alloc.dupe(u8, id);
    };
    defer resolved.deinit(alloc); // Free every owned field.

    // Format resolved URI back to string
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // An allocating writer only fails when it is out of memory.
    resolved.format(&aw.writer) catch return error.OutOfMemory;
    return try aw.toOwnedSlice();
}

fn compileNode(a: std.mem.Allocator, v: Value, location: []const u8, limits: *CompileLimits, err: *ParseError, sdepth: u16) CompileError!*SchemaNode {
    // Defense-in-depth (NQUAL): bound the STRUCTURAL recursion depth so a
    // hand-built, pathologically deep schema tree fails compilation cleanly
    // rather than overflowing the native stack. Parsed schemas can never reach
    // this because the parser caps nesting well below `max_schema_depth`.
    if (sdepth > max_schema_depth) return schemaLimit(err);
    // The caller has a copy of the location as well.
    try limits.spend((@sizeOf(SchemaNode) + 2 * location.len) / 4, err);

    const node = try a.create(SchemaNode);
    node.* = .{ .location = try a.dupe(u8, location), .source = v };

    switch (v) {
        .bool => |b| {
            node.is_bool_schema = true;
            node.bool_value = b;
            return node;
        },
        .obj => |obj| {
            for (obj) |m| {
                if (!hasKeywordType(m)) return invalidSchema(err);
                if (std.mem.eql(u8, m.k, "$id")) {
                    if (m.v == .str) node.id = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "$anchor")) {
                    if (m.v == .str) node.anchor = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "$dynamicAnchor")) {
                    if (m.v == .str) node.dynamic_anchor = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "$ref")) {
                    node.ref = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "$dynamicRef")) {
                    node.dynamic_ref = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "$recursiveRef")) {
                    // Draft 2019-09. Ignoring it would accept what it rejects.
                    return unresolvedRef(err);
                } else if (std.mem.eql(u8, m.k, "dependencies")) {
                    // Draft 7 and before. The same applies.
                    return invalidSchema(err);
                } else if (std.mem.eql(u8, m.k, "$schema")) {
                    if (isOtherDraft(m.v.str)) return invalidSchema(err);
                } else if (std.mem.eql(u8, m.k, "type")) {
                    node.schema_type = try parseTypeKeyword(m.v, err);
                } else if (std.mem.eql(u8, m.k, "const")) {
                    node.const_val = m.v;
                } else if (std.mem.eql(u8, m.k, "enum")) {
                    if (m.v == .arr) node.enum_vals = m.v.arr;
                } else if (std.mem.eql(u8, m.k, "minimum")) {
                    if (m.v == .num) node.minimum = try parseNumberKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "maximum")) {
                    if (m.v == .num) node.maximum = try parseNumberKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "exclusiveMinimum")) {
                    if (m.v == .num) node.exclusive_minimum = try parseNumberKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "exclusiveMaximum")) {
                    if (m.v == .num) node.exclusive_maximum = try parseNumberKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "multipleOf")) {
                    if (m.v == .num) {
                        node.multiple_of = try parseNumberKeyword(m.v.num, err);
                        if (node.multiple_of.?.sign <= 0) return invalidSchema(err);
                        if (!number_mod.isDivisor(node.multiple_of.?)) return schemaLimit(err);
                    }
                } else if (std.mem.eql(u8, m.k, "minLength")) {
                    if (m.v == .num) node.min_length = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "maxLength")) {
                    if (m.v == .num) node.max_length = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "pattern")) {
                    if (m.v == .str) {
                        const re = try a.create(regex_mod.Regex);
                        // A regex compile failure (unsupported/oversized/invalid
                        // pattern) is a schema-compile error, not a raw error to
                        // propagate. Report it through the `err` out-param like
                        // every other schema-invalid failure (NQUAL-003).
                        re.* = regex_mod.Regex.compileWithin(m.v.str, a, limits.scratch, &limits.work) catch |e| return regexCompileError(e, err);
                        node.pattern = re;
                    }
                } else if (std.mem.eql(u8, m.k, "format")) {
                    if (limits.opts.format_assertion and !limits.opts.ignore_unknown_formats and
                        findFormat(m.v.str, limits.opts) == null)
                    {
                        err.* = .{ .code = .UnknownFormat, .line = 1, .col = 1, .offset = 0 };
                        return error.JsonParse;
                    }
                    node.format = try a.dupe(u8, m.v.str);
                } else if (std.mem.eql(u8, m.k, "minItems")) {
                    if (m.v == .num) node.min_items = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "maxItems")) {
                    if (m.v == .num) node.max_items = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "uniqueItems")) {
                    if (m.v == .bool) node.unique_items = m.v.bool;
                } else if (std.mem.eql(u8, m.k, "items")) {
                    const loc = try pointer.append(location, "items", a);
                    node.items = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "prefixItems")) {
                    if (m.v == .arr) {
                        var prefix: std.ArrayList(*SchemaNode) = .empty;
                        for (m.v.arr, 0..) |item, i| {
                            const loc = try pointer.appendIndex(location, i, a);
                            try prefix.append(a, try compileNode(a, item, loc, limits, err, sdepth + 1));
                        }
                        node.prefix_items = try prefix.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "contains")) {
                    const loc = try pointer.append(location, "contains", a);
                    node.contains = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "minContains")) {
                    if (m.v == .num) node.min_contains = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "maxContains")) {
                    if (m.v == .num) node.max_contains = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "minProperties")) {
                    if (m.v == .num) node.min_properties = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "maxProperties")) {
                    if (m.v == .num) node.max_properties = try parseIntKeyword(m.v.num, err);
                } else if (std.mem.eql(u8, m.k, "required")) {
                    if (m.v == .arr) {
                        var req: std.ArrayList([]const u8) = .empty;
                        for (m.v.arr) |item| {
                            if (item == .str) try req.append(a, try a.dupe(u8, item.str));
                        }
                        node.required = try req.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "properties")) {
                    if (m.v == .obj) {
                        var props: string_map.OrderedMap(*SchemaNode) = .empty;
                        for (m.v.obj) |prop| {
                            const loc = try std.fmt.allocPrint(a, "{s}/properties/{s}", .{ location, prop.k });
                            try props.put(a, try a.dupe(u8, prop.k), try compileNode(a, prop.v, loc, limits, err, sdepth + 1));
                        }
                        node.properties = props;
                    }
                } else if (std.mem.eql(u8, m.k, "patternProperties")) {
                    if (m.v == .obj) {
                        var patterns: std.ArrayList(PatternProperty) = .empty;
                        for (m.v.obj) |prop| {
                            const re = try a.create(regex_mod.Regex);
                            // Same as `pattern`: a compile failure on a
                            // patternProperties key is a schema-compile error,
                            // reported via `err` rather than propagated raw
                            // (NQUAL-003).
                            re.* = regex_mod.Regex.compileWithin(prop.k, a, limits.scratch, &limits.work) catch |e| return regexCompileError(e, err);
                            const loc = try pointer.append(location, prop.k, a);
                            try patterns.append(a, .{
                                .pattern = re,
                                .schema = try compileNode(a, prop.v, loc, limits, err, sdepth + 1),
                            });
                        }
                        node.pattern_properties = try patterns.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "additionalProperties")) {
                    const loc = try pointer.append(location, "additionalProperties", a);
                    node.additional_properties = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "propertyNames")) {
                    const loc = try pointer.append(location, "propertyNames", a);
                    node.property_names = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "dependentRequired")) {
                    if (m.v == .obj) {
                        var dep_req = string_map.Map([]const []const u8).init(a);
                        for (m.v.obj) |dep| {
                            if (dep.v == .arr) {
                                var reqs: std.ArrayList([]const u8) = .empty;
                                for (dep.v.arr) |r| {
                                    if (r == .str) try reqs.append(a, try a.dupe(u8, r.str));
                                }
                                try dep_req.put(try a.dupe(u8, dep.k), try reqs.toOwnedSlice(a));
                            }
                        }
                        node.dependent_required = dep_req;
                    }
                } else if (std.mem.eql(u8, m.k, "dependentSchemas")) {
                    if (m.v == .obj) {
                        var dep_sch: string_map.OrderedMap(*SchemaNode) = .empty;
                        for (m.v.obj) |dep| {
                            const loc = try pointer.append(location, dep.k, a);
                            try dep_sch.put(a, try a.dupe(u8, dep.k), try compileNode(a, dep.v, loc, limits, err, sdepth + 1));
                        }
                        node.dependent_schemas = dep_sch;
                    }
                } else if (std.mem.eql(u8, m.k, "allOf")) {
                    if (m.v == .arr) {
                        var schemas: std.ArrayList(*SchemaNode) = .empty;
                        for (m.v.arr, 0..) |s, i| {
                            const loc = try pointer.appendIndex(location, i, a);
                            try schemas.append(a, try compileNode(a, s, loc, limits, err, sdepth + 1));
                        }
                        node.all_of = try schemas.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "anyOf")) {
                    if (m.v == .arr) {
                        var schemas: std.ArrayList(*SchemaNode) = .empty;
                        for (m.v.arr, 0..) |s, i| {
                            const loc = try pointer.appendIndex(location, i, a);
                            try schemas.append(a, try compileNode(a, s, loc, limits, err, sdepth + 1));
                        }
                        node.any_of = try schemas.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "oneOf")) {
                    if (m.v == .arr) {
                        var schemas: std.ArrayList(*SchemaNode) = .empty;
                        for (m.v.arr, 0..) |s, i| {
                            const loc = try pointer.appendIndex(location, i, a);
                            try schemas.append(a, try compileNode(a, s, loc, limits, err, sdepth + 1));
                        }
                        node.one_of = try schemas.toOwnedSlice(a);
                    }
                } else if (std.mem.eql(u8, m.k, "not")) {
                    const loc = try pointer.append(location, "not", a);
                    node.not = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "if")) {
                    const loc = try pointer.append(location, "if", a);
                    node.if_schema = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "then")) {
                    const loc = try pointer.append(location, "then", a);
                    node.then_schema = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "else")) {
                    const loc = try pointer.append(location, "else", a);
                    node.else_schema = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "unevaluatedItems")) {
                    const loc = try pointer.append(location, "unevaluatedItems", a);
                    node.unevaluated_items = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "unevaluatedProperties")) {
                    const loc = try pointer.append(location, "unevaluatedProperties", a);
                    node.unevaluated_properties = try compileNode(a, m.v, loc, limits, err, sdepth + 1);
                } else if (std.mem.eql(u8, m.k, "$defs") or std.mem.eql(u8, m.k, "definitions")) {
                    if (m.v == .obj) {
                        var defs: string_map.OrderedMap(*SchemaNode) = .empty;
                        for (m.v.obj) |def| {
                            const loc = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ location, m.k, def.k });
                            try defs.put(a, try a.dupe(u8, def.k), try compileNode(a, def.v, loc, limits, err, sdepth + 1));
                        }
                        if (m.k[0] == '$') node.defs = defs else node.definitions = defs;
                    }
                }
            }
            return node;
        },
        else => return invalidSchema(err),
    }
}

fn unresolvedRef(err: *ParseError) error{JsonParse} {
    err.* = .{ .code = .RefUnresolved, .line = 1, .col = 1, .offset = 0 };
    return error.JsonParse;
}

fn invalidSchema(err: *ParseError) error{JsonParse} {
    err.* = .{ .code = .SchemaInvalid, .line = 1, .col = 1, .offset = 0 };
    return error.JsonParse;
}

/// A pattern the engine rejects makes the schema invalid; running out of memory
/// says nothing about the schema and is returned as it is.
fn regexCompileError(e: error{ InvalidPattern, OutOfMemory, WorkLimit }, err: *ParseError) CompileError {
    switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkLimit => return schemaLimit(err),
        error.InvalidPattern => return invalidSchema(err),
    }
}

/// JSON5 and CBOR have numbers that are not finite. They are no bounds.
fn parseNumberKeyword(n: Number, err: *ParseError) error{JsonParse}!number_mod.Parts {
    const parts = number_mod.split(n);
    if (parts.kind != .finite) return invalidSchema(err);
    if (parts.saturated()) return schemaLimit(err);
    return parts;
}

/// Whether the value of a keyword has the type the keyword needs. Ignoring one
/// that has another type would accept what the schema is meant to reject. True
/// for what is no keyword, and for keywords that `compileNode` checks itself.
fn hasKeywordType(m: Member) bool {
    const Type = enum { string, number, boolean, array, object, strings, lists_of_strings };
    const types = std.StaticStringMap(Type).initComptime(.{
        .{ "$schema", .string },                     .{ "$id", .string },               .{ "$anchor", .string },
        .{ "$dynamicAnchor", .string },              .{ "$ref", .string },              .{ "$dynamicRef", .string },
        .{ "pattern", .string },                     .{ "format", .string },            .{ "minimum", .number },
        .{ "maximum", .number },                     .{ "exclusiveMinimum", .number },  .{ "exclusiveMaximum", .number },
        .{ "multipleOf", .number },                  .{ "minLength", .number },         .{ "maxLength", .number },
        .{ "minItems", .number },                    .{ "maxItems", .number },          .{ "minContains", .number },
        .{ "maxContains", .number },                 .{ "minProperties", .number },     .{ "maxProperties", .number },
        .{ "uniqueItems", .boolean },                .{ "enum", .array },               .{ "prefixItems", .array },
        .{ "allOf", .array },                        .{ "anyOf", .array },              .{ "oneOf", .array },
        .{ "properties", .object },                  .{ "patternProperties", .object }, .{ "dependentSchemas", .object },
        .{ "$defs", .object },                       .{ "definitions", .object },       .{ "required", .strings },
        .{ "dependentRequired", .lists_of_strings },
    });
    return switch (types.get(m.k) orelse return true) {
        .string => m.v == .str,
        .number => m.v == .num,
        .boolean => m.v == .bool,
        .array => m.v == .arr,
        .object => m.v == .obj,
        .strings => isListOfStrings(m.v),
        .lists_of_strings => m.v == .obj and for (m.v.obj) |dep| {
            if (!isListOfStrings(dep.v)) break false;
        } else true,
    };
}

/// Whether `uri` is that of another draft of JSON Schema than 2020-12. A URI of
/// someone else can be that of an extension of it.
fn isOtherDraft(uri: []const u8) bool {
    const start = (std.mem.indexOf(u8, uri, "://") orelse return false) + 3;
    const name = std.mem.cutPrefix(u8, uri[start..], "json-schema.org/draft") orelse return false;
    return !std.mem.startsWith(u8, name, "/2020-12/");
}

fn isListOfStrings(v: Value) bool {
    if (v != .arr) return false;
    for (v.arr) |item| if (item != .str) return false;
    return true;
}

/// Parse a JSON Schema numeric keyword that must be a non-negative integer
/// (minItems, maxItems, minLength, maxLength, minProperties, maxProperties,
/// minContains, maxContains).
///
/// The value is a normalized `Number` (sign * digits * 10^exp10), so the
/// magnitude implied by `exp10` MUST be honored: `1e2` is 100, not 1. Negative
/// and fractional values make the schema invalid.
fn parseIntKeyword(n: Number, err: *ParseError) error{JsonParse}!u64 {
    const parts = number_mod.split(n);
    if (parts.kind != .finite or parts.sign < 0 or parts.exp < 0) return invalidSchema(err);

    // Build the integer magnitude. No string or array is as long as
    // the largest u64, so that it stands for everything above it.
    var value: u64 = 0;
    for ([_][]const u8{ parts.int, parts.frac }) |digits| for (digits) |c| {
        value = std.math.mul(u64, value, 10) catch return std.math.maxInt(u64);
        value = std.math.add(u64, value, c -% '0') catch return std.math.maxInt(u64);
    };
    if (value == 0) return 0;
    var exp = parts.exp;
    while (exp > 0) : (exp -= 1) {
        value = std.math.mul(u64, value, 10) catch return std.math.maxInt(u64);
    }

    return value;
}

/// The types a `type` keyword names. Unknown and repeated names are invalid.
fn parseTypeKeyword(v: Value, err: *ParseError) error{JsonParse}!std.EnumSet(TypeName) {
    var types: std.EnumSet(TypeName) = .empty;
    const names = if (v == .arr) v.arr else &[_]Value{v};
    if (names.len == 0) return invalidSchema(err);
    for (names) |name| {
        if (name != .str) return invalidSchema(err);
        const t = std.meta.stringToEnum(TypeName, name.str) orelse return invalidSchema(err);
        if (types.contains(t)) return invalidSchema(err);
        types.insert(t);
    }
    return types;
}

/// Why validation stopped before it reached a verdict.
///
/// `error.UnknownFormat` is for a schema that was compiled with other options.
///
/// None of these says that an instance does or does not match. They therefore
/// end the whole validation, through every nested context: inside `not`, `if`,
/// `oneOf`, ... "could not tell" must never be read as "did not match".
const ValidateError = error{ OutOfMemory, RegexLimit, ValidationLimit, DepthLimit, RefUnresolved, UnknownFormat };

/// Steps for visiting one schema node with one value.
const node_steps = 8;

/// The schema resources that validation has entered to get to a node.
const Scope = struct {
    resource: *const SchemaNode,
    outer: ?*const Scope,
};

const ValidationContext = struct {
    allocator: std.mem.Allocator,
    errors: std.ArrayList(ValidationError),
    /// Set by the first failed keyword. `errors` cannot tell, because
    /// `max_errors` limits what it records.
    failed: bool,
    /// What is left of `max_validation_steps`. Shared with nested contexts:
    /// their number is what can grow out of proportion.
    steps: *u64,
    /// Memory for matching patterns. Shared with nested contexts.
    scratch: *regex_mod.Scratch,
    opts: SchemaOptions,
    schema: *const CompiledSchema,
    /// The innermost resource, whose entry is on the stack of `validateNode`
    scope: ?*const Scope,

    fn init(a: std.mem.Allocator, sch: *const CompiledSchema, opts: SchemaOptions, steps: *u64, scratch: *regex_mod.Scratch) ValidationContext {
        return .{
            .allocator = a,
            .errors = .empty,
            .failed = false,
            .steps = steps,
            .scratch = scratch,
            .opts = opts,
            .schema = sch,
            .scope = null,
        };
    }

    /// A context for a subschema whose failures do not fail `self`.
    fn nested(self: *ValidationContext) error{ValidationLimit}!ValidationContext {
        try self.spend(2 * node_steps);
        var ctx = init(self.allocator, self.schema, self.opts, self.steps, self.scratch);
        ctx.scope = self.scope;
        return ctx;
    }

    fn deinit(self: *ValidationContext) void {
        // Free error strings
        for (self.errors.items) |err| freeError(self.allocator, err);
        self.errors.deinit(self.allocator);
    }

    /// Account for `n` steps before taking them.
    fn spend(self: *ValidationContext, n: u64) error{ValidationLimit}!void {
        if (n > self.steps.*) {
            self.steps.* = 0;
            return error.ValidationLimit;
        }
        self.steps.* -= n;
    }

    /// For `value_compare`
    pub const step = spend;

    /// Account for looking up every key of `obj` in a hash map.
    fn spendKeys(self: *ValidationContext, obj: []const Member) error{ValidationLimit}!void {
        for (obj) |m| try self.spend(1 + m.k.len / 64);
    }

    /// Match `str` against `pattern` within both step limits.
    fn matches(self: *ValidationContext, pattern: *const regex_mod.Regex, str: []const u8) ValidateError!bool {
        const allowed = @as(u64, self.opts.regex_max_steps) * (1 + str.len / 256);
        const max = @min(allowed, self.steps.*, std.math.maxInt(u32));
        var budget: regex_mod.Budget = .{ .remaining = @intCast(max) };
        defer self.steps.* -= max - budget.remaining;
        return pattern.matchWithin(str, &budget, self.scratch) catch |e| switch (e) {
            error.RegexLimit => if (max < allowed) error.ValidationLimit else error.RegexLimit,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Whether `str` has the format `name`.
    fn hasFormat(self: *ValidationContext, name: []const u8, str: []const u8) ValidateError!bool {
        const known = findFormat(name, self.opts) orelse return if (self.opts.ignore_unknown_formats) true else error.UnknownFormat;
        try self.spend(str.len / 16);
        const format = switch (known) {
            .custom => |validator| return validator.validate(str),
            .built_in => |format| format,
        };
        if (format != .regex) return format_mod.matches(format, str);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        _ = regex_mod.Regex.compileWithin(str, arena.allocator(), self.allocator, self.steps) catch |e| return switch (e) {
            error.InvalidPattern => false,
            error.WorkLimit => error.ValidationLimit,
            error.OutOfMemory => error.OutOfMemory,
        };
        return true;
    }

    /// Whether two of `items` are equal. Only those with the same hash are
    /// compared, so that a long array does not take the square of its length.
    fn hasDuplicates(self: *ValidationContext, items: []const Value) ValidateError!bool {
        const Entry = struct {
            hash: u64,
            value: Value,

            fn lessThan(_: void, lhs: @This(), rhs: @This()) bool {
                return lhs.hash < rhs.hash;
            }
        };
        const entries = try self.allocator.alloc(Entry, items.len);
        defer self.allocator.free(entries);
        for (entries, items) |*entry, item| entry.* = .{ .hash = try value_compare.hash(self, item), .value = item };
        std.mem.sort(Entry, entries, {}, Entry.lessThan);
        for (entries, 1..) |entry, next| {
            for (entries[next..]) |other| {
                if (other.hash != entry.hash) break;
                if (try value_compare.eql(self, entry.value, other.value)) return true;
            }
        }
        return false;
    }

    /// The pointer to a member of `base`, owned by the caller.
    fn allocPtr(self: *ValidationContext, base: []const u8, key: []const u8) ![]const u8 {
        try self.spend((base.len + key.len) / 16);
        return pointer.append(base, key, self.allocator);
    }

    /// The pointer to an item of `base`, owned by the caller.
    fn allocIdxPtr(self: *ValidationContext, base: []const u8, idx: usize) ![]const u8 {
        try self.spend(base.len / 16);
        return pointer.appendIndex(base, idx, self.allocator);
    }

    fn addError(self: *ValidationContext, inst_ptr: []const u8, schema_ptr: []const u8, keyword: []const u8, message: []const u8) !void {
        self.failed = true;
        if (self.errors.items.len >= self.opts.max_errors) return;
        try self.spend(node_steps + (inst_ptr.len + schema_ptr.len) / 64);

        const err = try makeError(self.allocator, inst_ptr, schema_ptr, keyword, message);
        errdefer freeError(self.allocator, err);
        try self.errors.append(self.allocator, err);
    }
};

fn makeError(a: std.mem.Allocator, inst_ptr: []const u8, schema_ptr: []const u8, keyword: []const u8, message: []const u8) !ValidationError {
    const instance_copy = try a.dupe(u8, inst_ptr);
    errdefer a.free(instance_copy);
    const schema_copy = try a.dupe(u8, schema_ptr);
    errdefer a.free(schema_copy);
    const keyword_copy = try a.dupe(u8, keyword);
    errdefer a.free(keyword_copy);
    return .{
        .instance_ptr = instance_copy,
        .schema_ptr = schema_copy,
        .keyword = keyword_copy,
        .message = try a.dupe(u8, message),
    };
}

fn freeError(a: std.mem.Allocator, err: ValidationError) void {
    a.free(err.instance_ptr);
    a.free(err.schema_ptr);
    a.free(err.keyword);
    a.free(err.message);
}

/// Validate `inst` against a compiled schema.
///
/// Returns `error.RegexLimit` when a pattern needs more than
/// `opts.regex_max_steps` steps on a string of the instance: whether the
/// instance is valid is then unknown, and the caller must not accept it.
/// Returns `error.ValidationLimit` in the same way when the whole validation
/// needs more than `opts.max_validation_steps` steps.
/// Returns `error.DepthLimit` when following references takes more than
/// `opts.max_ref_depth` levels, or instance and schema are nested too deeply.
pub fn validate(a: std.mem.Allocator, sch: *const CompiledSchema, inst: Value, opts: SchemaOptions) !ValidationReport {
    var steps = opts.max_validation_steps;
    var scratch: regex_mod.Scratch = .{ .a = a };
    defer scratch.deinit();
    var ctx = ValidationContext.init(a, sch, opts, &steps, &scratch);
    errdefer ctx.deinit();

    try validateNode(&ctx, inst, sch.root, "", null, 0, 0);

    const errors = try ctx.errors.toOwnedSlice(a);

    // Sort errors deterministically
    std.mem.sort(ValidationError, errors, {}, struct {
        fn lessThan(_: void, lhs: ValidationError, rhs: ValidationError) bool {
            const ptr_cmp = std.mem.order(u8, lhs.instance_ptr, rhs.instance_ptr);
            if (ptr_cmp != .eq) return ptr_cmp == .lt;
            const sch_cmp = std.mem.order(u8, lhs.schema_ptr, rhs.schema_ptr);
            if (sch_cmp != .eq) return sch_cmp == .lt;
            return std.mem.order(u8, lhs.keyword, rhs.keyword) == .lt;
        }
    }.lessThan);

    return .{
        .ok = !ctx.failed,
        .errors = errors,
    };
}

/// `ref` as a full URI, or as it is if there is no base to resolve it against.
/// Null if it cannot be resolved. Owned by the caller.
fn resolveRefUri(alloc: std.mem.Allocator, ref: []const u8, base_uri: []const u8) error{OutOfMemory}!?[]const u8 {
    // A scheme ends at a colon before any other delimiter.
    const delimiter = std.mem.indexOfAny(u8, ref, ":/?#");
    const has_scheme = if (delimiter) |pos| ref[pos] == ':' else false;
    if (has_scheme or base_uri.len == 0) return try alloc.dupe(u8, ref);

    // The fragment is kept as it is, so that it need not be valid in a URI.
    const frag_pos = std.mem.indexOfScalar(u8, ref, '#') orelse ref.len;
    const parsed_ref = uri_mod.parse(ref[0..frag_pos]) catch return null;
    const parsed_base = uri_mod.parse(base_uri) catch return null;
    var resolved = uri_mod.resolve(alloc, parsed_base, parsed_ref) catch |e| {
        try propagateOom(e);
        return null;
    };
    defer resolved.deinit(alloc); // Free every owned field (scheme, host, path, query, …).

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // An allocating writer only fails when it is out of memory.
    resolved.format(&aw.writer) catch return error.OutOfMemory;
    aw.writer.writeAll(ref[frag_pos..]) catch return error.OutOfMemory;
    return try aw.toOwnedSlice();
}

/// Resolve a $ref to a SchemaNode. Null if it leads nowhere; `compile` makes
/// that an error.
fn resolveRef(alloc: std.mem.Allocator, schema: *const CompiledSchema, fetched: *const string_map.Map(?u32), ref: []const u8, node: *const SchemaNode, limits: *CompileLimits, err: *ParseError) CompileError!?*const SchemaNode {
    const current_base = node.base_uri;
    try limits.spend(ref.len + current_base.len, err);
    // A reference without a path is to the current resource, whose base may be
    // a URI that others cannot be resolved against, such as a URN.
    const uri = if (ref.len == 0 or ref[0] == '#')
        try std.mem.concat(alloc, u8, &.{ current_base, ref })
    else
        try resolveRefUri(alloc, ref, current_base) orelse return null;
    defer alloc.free(uri);

    const frag_pos = std.mem.indexOfScalar(u8, uri, '#') orelse uri.len;
    const base_uri = uri[0..frag_pos];
    if ((fetched.get(base_uri) orelse null) == null and !try limits.mayUse(alloc, node.document, base_uri, err)) return null;
    const frag = if (frag_pos < uri.len) uri[frag_pos + 1 ..] else "";

    if (frag.len == 0 or frag[0] == '/') {
        const base_node = schema.id_registry.get(base_uri) orelse return null;
        return resolvePointer(alloc, base_node, frag, limits, err);
    }
    return schema.anchors.get(uri) orelse schema.dynamic_anchors.get(uri);
}

/// Resolve a JSON pointer within a SchemaNode tree
fn resolvePointer(alloc: std.mem.Allocator, root: *const SchemaNode, ptr: []const u8, limits: *CompileLimits, err: *ParseError) CompileError!?*const SchemaNode {
    if (ptr.len == 0) return root;
    if (ptr[0] != '/') return null;

    // A decoded segment is never longer than the encoded one.
    const buf = try alloc.alloc(u8, ptr.len);
    defer alloc.free(buf);

    var current = root;
    var segments = std.mem.splitScalar(u8, ptr[1..], '/');
    while (segments.next()) |segment| {
        const keyword = decodePointerSegment(segment, buf);

        // Keywords with one subschema
        if (navigateSchema(current, keyword)) |node| {
            current = node;
            continue;
        }

        // Keywords with several, of which the next segment names one. The name
        // can be empty.
        const container = std.meta.stringToEnum(SchemaContainer, keyword) orelse return null;
        const name = decodePointerSegment(segments.next() orelse return null, buf);
        current = switch (container) {
            .@"$defs" => if (current.defs) |defs| defs.get(name) else null,
            .definitions => if (current.definitions) |defs| defs.get(name) else null,
            .properties => if (current.properties) |props| props.get(name) else null,
            .dependentSchemas => if (current.dependent_schemas) |schemas| schemas.get(name) else null,
            .patternProperties => for (current.pattern_properties orelse &.{}) |pp| {
                try limits.spend(1 + name.len / 64, err);
                if (std.mem.eql(u8, pp.pattern.pattern, name)) break pp.schema;
            } else null,
            .prefixItems => nodeAt(current.prefix_items, name),
            .allOf => nodeAt(current.all_of, name),
            .anyOf => nodeAt(current.any_of, name),
            .oneOf => nodeAt(current.one_of, name),
        } orelse return null;
    }
    return current;
}

/// Keywords whose value holds several subschemas
const SchemaContainer = enum {
    @"$defs",
    definitions,
    properties,
    dependentSchemas,
    patternProperties,
    prefixItems,
    allOf,
    anyOf,
    oneOf,
};

/// The node at a JSON pointer array index: digits without leading zeros.
fn nodeAt(nodes: ?[]*SchemaNode, index: []const u8) ?*SchemaNode {
    const items = nodes orelse return null;
    if (index.len == 0 or (index.len > 1 and index[0] == '0')) return null;
    for (index) |c| if (!std.ascii.isDigit(c)) return null;
    const i = std.fmt.parseInt(usize, index, 10) catch return null;
    return if (i < items.len) items[i] else null;
}

/// Decode a segment of a JSON pointer in a URI fragment into `buf`, which must
/// be at least as long: percent-encoding first, then `~1` (/) and `~0` (~).
fn decodePointerSegment(segment: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < segment.len) : (len += 1) {
        if (segment[i] == '%' and i + 2 < segment.len) {
            if (unicode.parseHex2(segment[i + 1 ..][0..2])) |byte| {
                buf[len] = byte;
                i += 3;
                continue;
            }
        }
        buf[len] = segment[i];
        i += 1;
    }

    var out: usize = 0;
    i = 0;
    while (i < len) : (out += 1) {
        if (buf[i] == '~' and i + 1 < len and (buf[i + 1] == '0' or buf[i + 1] == '1')) {
            buf[out] = if (buf[i + 1] == '0') '~' else '/';
            i += 2;
        } else {
            buf[out] = buf[i];
            i += 1;
        }
    }
    return buf[0..out];
}

fn navigateSchema(node: *const SchemaNode, segment: []const u8) ?*const SchemaNode {
    // Direct schema node keyword references
    if (std.mem.eql(u8, segment, "items")) return node.items;
    if (std.mem.eql(u8, segment, "additionalProperties")) return node.additional_properties;
    if (std.mem.eql(u8, segment, "not")) return node.not;
    if (std.mem.eql(u8, segment, "if")) return node.if_schema;
    if (std.mem.eql(u8, segment, "then")) return node.then_schema;
    if (std.mem.eql(u8, segment, "else")) return node.else_schema;
    if (std.mem.eql(u8, segment, "contains")) return node.contains;
    if (std.mem.eql(u8, segment, "propertyNames")) return node.property_names;
    if (std.mem.eql(u8, segment, "unevaluatedItems")) return node.unevaluated_items;
    if (std.mem.eql(u8, segment, "unevaluatedProperties")) return node.unevaluated_properties;

    return null;
}

/// The members or items of one value that a schema has evaluated, by index
const Evaluated = std.DynamicBitSetUnmanaged;

/// Validate `inst` against `node`. If it is valid, what `node` has evaluated of
/// it is added to `outer`, which belongs to the schema around `node` for the
/// same value. Null if there is none, or it does not need to know.
fn validateNode(ctx: *ValidationContext, inst: Value, node: *const SchemaNode, inst_ptr: []const u8, outer_evaluated: ?*Evaluated, depth: u16, sdepth: u16) ValidateError!void {
    // Defense-in-depth (NQUAL): bound the TOTAL structural recursion depth
    // (every nested validateNode call -- structural keywords AND $ref hops)
    // separately from the `$ref`-only `depth` counter. A caller that hand-builds
    // a pathologically deep schema or instance tree could otherwise overflow the
    // native stack during validation. Parsed schemas/instances can never reach
    // this (parser nesting cap is well below `max_schema_depth`).
    //
    // ASR-021 / GAP-002: exceeding either limit must not look like a match, nor
    // like a mismatch, which a surrounding `not` turns into a match. It ends the
    // whole validation without a verdict (SONNY-8483).
    if (sdepth > max_schema_depth or depth > ctx.opts.max_ref_depth) return error.DepthLimit;

    try ctx.spend(node_steps);

    // Boolean schema
    if (node.is_bool_schema) {
        if (!node.bool_value) {
            try ctx.addError(inst_ptr, node.location, "false", "schema is false");
        }
        return;
    }

    const outer = ctx.scope;
    defer ctx.scope = outer;
    var scope: Scope = undefined;
    if (node.resource) |resource| if (outer == null or outer.?.resource != resource) {
        scope = .{ .resource = resource, .outer = outer };
        ctx.scope = &scope;
    };

    // What this schema and those in the same place have evaluated. Not what
    // others have: `outer_evaluated` is only written to.
    const size = switch (inst) {
        .arr => |arr| arr.len,
        .obj => |obj| obj.len,
        else => 0,
    };
    var evaluated_set: Evaluated = .{};
    defer evaluated_set.deinit(ctx.allocator);
    var evaluated: ?*Evaluated = null;
    if (size > 0 and (outer_evaluated != null or node.unevaluated_items != null or node.unevaluated_properties != null)) {
        try ctx.spend(size / 256);
        evaluated_set = try .initEmpty(ctx.allocator, size);
        evaluated = &evaluated_set;
    }
    const failed_before = ctx.failed;
    ctx.failed = false;

    if (node.ref != null) {
        const ref_node = node.ref_node orelse return error.RefUnresolved;
        try validateNode(ctx, inst, ref_node, inst_ptr, evaluated, depth + 1, sdepth + 1);
    }

    if (node.dynamic_ref != null) {
        var ref_node = node.dynamic_ref_node orelse return error.RefUnresolved;
        if (node.dynamic_ref_anchor) |name| {
            // The outermost resource with an anchor of that name wins.
            var next = ctx.scope;
            while (next) |entered| : (next = entered.outer) {
                try ctx.spend(1 + name.len / 64);
                ref_node = entered.resource.dynamic_anchors.get(name) orelse ref_node;
            }
        }
        try validateNode(ctx, inst, ref_node, inst_ptr, evaluated, depth + 1, sdepth + 1);
    }

    const number: ?number_mod.Parts = if (inst == .num) blk: {
        // Read once here, and up to four times by the comparisons below.
        // `multipleOf` divides digit by digit.
        try ctx.spend(inst.num.digits.len / if (node.multiple_of == null) @as(u64, 4) else 2);
        break :blk number_mod.split(inst.num);
    } else null;

    // Type validation
    if (node.schema_type) |types| {
        const type_valid = switch (inst) {
            .null => types.contains(.null),
            .bool => types.contains(.boolean),
            .str => types.contains(.string),
            .arr => types.contains(.array),
            .obj => types.contains(.object),
            .num => types.contains(.number) or (types.contains(.integer) and number.?.isInteger()),
        };
        if (!type_valid) {
            try ctx.addError(inst_ptr, node.location, "type", "type mismatch");
        }
    }

    // Const validation
    if (node.const_val) |cv| {
        if (!try value_compare.eql(ctx, inst, cv)) {
            try ctx.addError(inst_ptr, node.location, "const", "value mismatch");
        }
    }

    // Enum validation
    if (node.enum_vals) |ev| {
        var found = false;
        for (ev) |e| {
            if (try value_compare.eql(ctx, inst, e)) {
                found = true;
                break;
            }
        }
        if (!found) {
            try ctx.addError(inst_ptr, node.location, "enum", "not in enum");
        }
    }

    // Number validations
    if (number) |num| {
        // Infinity and NaN fail every numeric keyword.
        const finite = num.kind == .finite;
        const compared = node.minimum != null or node.maximum != null or
            node.exclusive_minimum != null or node.exclusive_maximum != null or node.multiple_of != null;
        if (compared and num.saturated()) return error.ValidationLimit;

        if (node.minimum) |min| {
            if (!finite or number_mod.compareParts(num, min) < 0) {
                try ctx.addError(inst_ptr, node.location, "minimum", "must be >= minimum");
            }
        }

        if (node.maximum) |max| {
            if (!finite or number_mod.compareParts(num, max) > 0) {
                try ctx.addError(inst_ptr, node.location, "maximum", "exceeds maximum");
            }
        }

        if (node.exclusive_minimum) |min| {
            if (!finite or number_mod.compareParts(num, min) <= 0) {
                try ctx.addError(inst_ptr, node.location, "exclusiveMinimum", "must be > exclusiveMinimum");
            }
        }

        if (node.exclusive_maximum) |max| {
            if (!finite or number_mod.compareParts(num, max) >= 0) {
                try ctx.addError(inst_ptr, node.location, "exclusiveMaximum", "must be < exclusiveMaximum");
            }
        }

        if (node.multiple_of) |mult| {
            // It squares as often as the difference of the exponents has bits.
            try ctx.spend(@bitSizeOf(u64) - @clz(@abs(num.exp - mult.exp)));
            if (!number_mod.isMultipleOfParts(num, mult)) {
                try ctx.addError(inst_ptr, node.location, "multipleOf", "not a multiple");
            }
        }
    }

    // String validations
    if (inst == .str) {
        const str = inst.str;

        // PERF-005: compute the UTF-8 code-point length at most once per string,
        // only when a length keyword is present. The previous code walked the
        // string twice when both minLength and maxLength were set.
        if (node.min_length != null or node.max_length != null) {
            try ctx.spend(str.len / 16);
            const len = countUtf8CodePoints(str);
            if (node.min_length) |min| {
                if (len < min) {
                    try ctx.addError(inst_ptr, node.location, "minLength", "string too short");
                }
            }
            if (node.max_length) |max| {
                if (len > max) {
                    try ctx.addError(inst_ptr, node.location, "maxLength", "string too long");
                }
            }
        }

        if (node.pattern) |pat| {
            if (!try ctx.matches(pat, str)) {
                try ctx.addError(inst_ptr, node.location, "pattern", "does not match pattern");
            }
        }

        if (node.format) |fmt| {
            if (ctx.opts.format_assertion) {
                if (!try ctx.hasFormat(fmt, str)) {
                    var msg_buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "must match format {s}", .{fmt}) catch "invalid format";
                    try ctx.addError(inst_ptr, node.location, "format", msg);
                }
            }
        }
    }

    // Array validations
    if (inst == .arr) {
        const arr = inst.arr;

        if (node.min_items) |min| {
            if (arr.len < min) {
                try ctx.addError(inst_ptr, node.location, "minItems", "too few items");
            }
        }

        if (node.max_items) |max| {
            if (arr.len > max) {
                try ctx.addError(inst_ptr, node.location, "maxItems", "too many items");
            }
        }

        if (node.unique_items) {
            if (try ctx.hasDuplicates(arr)) {
                try ctx.addError(inst_ptr, node.location, "uniqueItems", "items not unique");
            }
        }

        // Prefix items
        var prefix_len: usize = 0;
        if (node.prefix_items) |prefix| {
            prefix_len = prefix.len;
            try ctx.spend(prefix.len);
            for (prefix, 0..) |schema, i| {
                if (i < arr.len) {
                    const item_ptr = try ctx.allocIdxPtr(inst_ptr, i);
                    defer ctx.allocator.free(item_ptr);
                    try validateNode(ctx, arr[i], schema, item_ptr, null, depth, sdepth + 1);
                    if (evaluated) |set| set.set(i);
                }
            }
        }

        // Items schema (only for items beyond prefix_len)
        if (node.items) |items_schema| {
            if (prefix_len < arr.len) {
                for (arr[prefix_len..], prefix_len..) |item, i| {
                    const item_ptr = try ctx.allocIdxPtr(inst_ptr, i);
                    defer ctx.allocator.free(item_ptr);
                    try validateNode(ctx, item, items_schema, item_ptr, null, depth, sdepth + 1);
                    if (evaluated) |set| set.set(i);
                }
            }
        }

        // Contains
        if (node.contains) |contains_schema| {
            var count: u64 = 0;
            for (arr, 0..) |item, i| {
                var sub_ctx = try ctx.nested();
                defer sub_ctx.deinit();
                try validateNode(&sub_ctx, item, contains_schema, "", null, depth, sdepth + 1);
                if (!sub_ctx.failed) {
                    count += 1;
                    if (evaluated) |set| set.set(i);
                }
            }

            const min_contains = node.min_contains orelse 1;
            if (count < min_contains) {
                try ctx.addError(inst_ptr, node.location, "contains", "too few matches");
            }
            if (node.max_contains) |max| {
                if (count > max) {
                    try ctx.addError(inst_ptr, node.location, "contains", "too many matches");
                }
            }
        }
    }

    // Object validations
    if (inst == .obj) {
        const obj = inst.obj;

        if (node.min_properties) |min| {
            if (obj.len < min) {
                try ctx.addError(inst_ptr, node.location, "minProperties", "too few properties");
            }
        }

        if (node.max_properties) |max| {
            if (obj.len > max) {
                try ctx.addError(inst_ptr, node.location, "maxProperties", "too many properties");
            }
        }

        // Required
        if (node.required) |required| {
            try ctx.spend(required.len);
            for (required) |req| {
                if (try value_compare.findMember(ctx, obj, req) == null) {
                    try ctx.addError(inst_ptr, node.location, "required", "missing required property");
                }
            }
        }

        // Properties
        if (node.properties) |properties| {
            try ctx.spendKeys(obj);
            for (obj, 0..) |m, i| {
                if (properties.get(m.k)) |prop_schema| {
                    const prop_ptr = try ctx.allocPtr(inst_ptr, m.k);
                    defer ctx.allocator.free(prop_ptr);
                    try validateNode(ctx, m.v, prop_schema, prop_ptr, null, depth, sdepth + 1);
                    if (evaluated) |set| set.set(i);
                }
            }
        }

        // Pattern properties
        if (node.pattern_properties) |patterns| {
            for (obj, 0..) |m, i| {
                for (patterns) |pp| {
                    if (try ctx.matches(pp.pattern, m.k)) {
                        const prop_ptr = try ctx.allocPtr(inst_ptr, m.k);
                        defer ctx.allocator.free(prop_ptr);
                        try validateNode(ctx, m.v, pp.schema, prop_ptr, null, depth, sdepth + 1);
                        if (evaluated) |set| set.set(i);
                    }
                }
            }
        }

        // Additional properties
        if (node.additional_properties) |ap_schema| {
            try ctx.spendKeys(obj);
            for (obj, 0..) |m, i| {
                var covered = false;

                if (node.properties) |props| {
                    if (props.contains(m.k)) covered = true;
                }

                if (!covered and node.pattern_properties != null) {
                    for (node.pattern_properties.?) |pp| {
                        if (try ctx.matches(pp.pattern, m.k)) {
                            covered = true;
                            break;
                        }
                    }
                }

                if (!covered) {
                    const prop_ptr = try ctx.allocPtr(inst_ptr, m.k);
                    defer ctx.allocator.free(prop_ptr);
                    try validateNode(ctx, m.v, ap_schema, prop_ptr, null, depth, sdepth + 1);
                    if (evaluated) |set| set.set(i);
                }
            }
        }

        // Property names
        if (node.property_names) |pn_schema| {
            for (obj) |m| {
                try validateNode(ctx, .{ .str = m.k }, pn_schema, inst_ptr, null, depth, sdepth + 1);
            }
        }

        // Dependent required
        if (node.dependent_required) |dep_req| {
            try ctx.spendKeys(obj);
            for (obj) |m| {
                if (dep_req.get(m.k)) |reqs| {
                    try ctx.spend(reqs.len);
                    for (reqs) |req| {
                        if (try value_compare.findMember(ctx, obj, req) == null) {
                            try ctx.addError(inst_ptr, node.location, "dependentRequired", "missing dependent property");
                        }
                    }
                }
            }
        }

        // Dependent schemas
        if (node.dependent_schemas) |dep_sch| {
            try ctx.spendKeys(obj);
            for (obj) |m| {
                if (dep_sch.get(m.k)) |schema| {
                    try validateNode(ctx, inst, schema, inst_ptr, evaluated, depth, sdepth + 1);
                }
            }
        }
    }

    // allOf
    if (node.all_of) |schemas| {
        for (schemas) |schema| {
            try validateNode(ctx, inst, schema, inst_ptr, evaluated, depth, sdepth + 1);
        }
    }

    // anyOf - every matching branch counts for `evaluated`
    if (node.any_of) |schemas| {
        var valid = false;
        for (schemas) |schema| {
            var sub_ctx = try ctx.nested();
            defer sub_ctx.deinit();
            try validateNode(&sub_ctx, inst, schema, inst_ptr, evaluated, depth, sdepth + 1);
            if (!sub_ctx.failed) {
                valid = true;
            }
        }
        if (!valid) {
            try ctx.addError(inst_ptr, node.location, "anyOf", "no schema matched");
        }
    }

    // oneOf
    if (node.one_of) |schemas| {
        var valid_count: usize = 0;
        for (schemas) |schema| {
            var sub_ctx = try ctx.nested();
            defer sub_ctx.deinit();
            try validateNode(&sub_ctx, inst, schema, inst_ptr, evaluated, depth, sdepth + 1);
            if (!sub_ctx.failed) {
                valid_count += 1;
            }
        }
        if (valid_count != 1) {
            try ctx.addError(inst_ptr, node.location, "oneOf", "must match exactly one");
        }
    }

    // not
    if (node.not) |not_schema| {
        var sub_ctx = try ctx.nested();
        defer sub_ctx.deinit();
        try validateNode(&sub_ctx, inst, not_schema, inst_ptr, null, depth, sdepth + 1);
        if (!sub_ctx.failed) {
            try ctx.addError(inst_ptr, node.location, "not", "must not match");
        }
    }

    // if/then/else
    if (node.if_schema) |if_sch| {
        var sub_ctx = try ctx.nested();
        defer sub_ctx.deinit();
        try validateNode(&sub_ctx, inst, if_sch, inst_ptr, evaluated, depth, sdepth + 1);

        if (!sub_ctx.failed) {
            if (node.then_schema) |then_sch| {
                try validateNode(ctx, inst, then_sch, inst_ptr, evaluated, depth, sdepth + 1);
            }
        } else {
            if (node.else_schema) |else_sch| {
                try validateNode(ctx, inst, else_sch, inst_ptr, evaluated, depth, sdepth + 1);
            }
        }
    }

    // Unevaluated properties
    if (inst == .obj and node.unevaluated_properties != null) {
        const obj = inst.obj;
        try ctx.spend(obj.len);
        for (obj, 0..) |m, i| {
            if (!evaluated_set.isSet(i)) {
                evaluated_set.set(i);
                const prop_ptr = try ctx.allocPtr(inst_ptr, m.k);
                defer ctx.allocator.free(prop_ptr);
                try validateNode(ctx, m.v, node.unevaluated_properties.?, prop_ptr, null, depth, sdepth + 1);
            }
        }
    }

    // Unevaluated items
    if (inst == .arr and node.unevaluated_items != null) {
        const arr = inst.arr;
        try ctx.spend(arr.len);
        for (arr, 0..) |item, i| {
            if (!evaluated_set.isSet(i)) {
                evaluated_set.set(i);
                const item_ptr = try ctx.allocIdxPtr(inst_ptr, i);
                defer ctx.allocator.free(item_ptr);
                try validateNode(ctx, item, node.unevaluated_items.?, item_ptr, null, depth, sdepth + 1);
            }
        }
    }

    if (outer_evaluated) |outer_set| if (evaluated != null and !ctx.failed) {
        try ctx.spend(size / 256);
        outer_set.setUnion(evaluated_set);
    };
    ctx.failed = ctx.failed or failed_before;
}

/// Count UTF-8 code points in a string (for JSON Schema minLength/maxLength)
fn countUtf8CodePoints(str: []const u8) u64 {
    var count: u64 = 0;
    var i: usize = 0;
    while (i < str.len) {
        const byte = str[i];
        // Count number of leading 1 bits to determine code point size
        if (byte & 0x80 == 0) {
            // ASCII: 0xxxxxxx
            i += 1;
        } else if (byte & 0xE0 == 0xC0) {
            // 2-byte: 110xxxxx 10xxxxxx
            i += 2;
        } else if (byte & 0xF0 == 0xE0) {
            // 3-byte: 1110xxxx 10xxxxxx 10xxxxxx
            i += 3;
        } else if (byte & 0xF8 == 0xF0) {
            // 4-byte: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx
            i += 4;
        } else {
            // Invalid UTF-8 or continuation byte, skip
            i += 1;
        }
        count += 1;
    }
    return count;
}

const KnownFormat = union(enum) {
    custom: json.FormatValidator,
    built_in: format_mod.Format,
};

/// What checks the format `name`. Those of the caller come first.
fn findFormat(name: []const u8, opts: SchemaOptions) ?KnownFormat {
    for (opts.custom_formats orelse &.{}) |validator| {
        if (std.mem.eql(u8, validator.name, name)) return .{ .custom = validator };
    }
    return .{ .built_in = std.meta.stringToEnum(format_mod.Format, name) orelse return null };
}

test "validate type string" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"type\":\"string\"}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Valid
    const valid_json = "\"hello\"";
    var valid_doc = try json.parse(allocator, valid_json, .{}, &err);
    defer valid_doc.deinit();

    const valid_result = try validate(allocator, &compiled, valid_doc.root, .{});
    defer allocator.free(valid_result.errors);
    try std.testing.expect(valid_result.ok);

    // Invalid
    const invalid_json = "42";
    var invalid_doc = try json.parse(allocator, invalid_json, .{}, &err);
    defer invalid_doc.deinit();

    const invalid_result = try validate(allocator, &compiled, invalid_doc.root, .{});
    defer {
        for (invalid_result.errors) |e| {
            allocator.free(e.instance_ptr);
            allocator.free(e.schema_ptr);
            allocator.free(e.keyword);
            allocator.free(e.message);
        }
        allocator.free(invalid_result.errors);
    }
    try std.testing.expect(!invalid_result.ok);
}

test "NQUAL-003: invalid regex pattern reports SchemaInvalid via err" {
    const allocator = std.testing.allocator;

    // Alternation/grouping are now *supported* (the ECMA-262 engine is a Pike
    // NFA), so this test uses a genuinely invalid pattern — an unbalanced group
    // "(a" — to verify the schema compiler still surfaces a regex compile
    // failure through the `err` out-param as a SchemaInvalid parse error rather
    // than leaking the raw regex error with `err` left uninitialized. The
    // positive case (alternation actually validates) is covered by
    // "schema pattern alternation/grouping is supported" below and by the
    // co-located tests in regex_ecma262.zig.
    const schema_json = "{\"pattern\":\"(a\"}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    const result = compile(allocator, &schema_doc, .{}, null, &err);
    try std.testing.expectError(error.JsonParse, result);
    try std.testing.expectEqual(json.ErrorCode.SchemaInvalid, err.code);
}

test "schema pattern alternation/grouping is supported" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"pattern\":\"^(cat|dog)$\"}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    const Case = struct { json: []const u8, ok: bool };
    const cases = [_]Case{
        .{ .json = "\"cat\"", .ok = true },
        .{ .json = "\"dog\"", .ok = true },
        .{ .json = "\"fish\"", .ok = false },
    };
    for (cases) |c| {
        var d = try json.parse(allocator, c.json, .{}, &err);
        defer d.deinit();
        const r = try validate(allocator, &compiled, d.root, .{});
        defer {
            for (r.errors) |e| {
                allocator.free(e.instance_ptr);
                allocator.free(e.schema_ptr);
                allocator.free(e.keyword);
                allocator.free(e.message);
            }
            allocator.free(r.errors);
        }
        try std.testing.expectEqual(c.ok, r.ok);
    }
}

test "validate minimum" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"minimum\":10}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Invalid - below minimum
    const invalid_json = "5";
    var invalid_doc = try json.parse(allocator, invalid_json, .{}, &err);
    defer invalid_doc.deinit();

    const result = try validate(allocator, &compiled, invalid_doc.root, .{});
    defer {
        for (result.errors) |e| {
            allocator.free(e.instance_ptr);
            allocator.free(e.schema_ptr);
            allocator.free(e.keyword);
            allocator.free(e.message);
        }
        allocator.free(result.errors);
    }
    try std.testing.expect(!result.ok);
}

test "custom format validator" {
    const allocator = std.testing.allocator;

    // Custom format that requires strings to start with "TEST-"
    const test_format = struct {
        fn validate(str: []const u8) bool {
            return std.mem.startsWith(u8, str, "TEST-");
        }
    }.validate;

    const custom_formats = [_]json.FormatValidator{
        .{ .name = "test-format", .validate = test_format },
    };

    const schema_json =
        \\{"type":"string","format":"test-format"}
    ;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{ .custom_formats = &custom_formats }, null, &err);
    defer compiled.deinit();

    // Valid - starts with TEST-
    {
        const valid_json = "\"TEST-123\"";
        var valid_doc = try json.parse(allocator, valid_json, .{}, &err);
        defer valid_doc.deinit();

        const result = try validate(allocator, &compiled, valid_doc.root, .{
            .custom_formats = &custom_formats,
        });
        defer {
            for (result.errors) |e| {
                allocator.free(e.instance_ptr);
                allocator.free(e.schema_ptr);
                allocator.free(e.keyword);
                allocator.free(e.message);
            }
            allocator.free(result.errors);
        }
        try std.testing.expect(result.ok);
    }

    // Invalid - doesn't start with TEST-
    {
        const invalid_json = "\"INVALID-123\"";
        var invalid_doc = try json.parse(allocator, invalid_json, .{}, &err);
        defer invalid_doc.deinit();

        const result = try validate(allocator, &compiled, invalid_doc.root, .{
            .custom_formats = &custom_formats,
        });
        defer {
            for (result.errors) |e| {
                allocator.free(e.instance_ptr);
                allocator.free(e.schema_ptr);
                allocator.free(e.keyword);
                allocator.free(e.message);
            }
            allocator.free(result.errors);
        }
        try std.testing.expect(!result.ok);
    }
}

/// Free the heap-allocated strings inside a ValidationReport's errors slice and
/// the slice itself. Mirrors the cleanup boilerplate used by the tests above.
fn freeReport(allocator: std.mem.Allocator, result: ValidationReport) void {
    for (result.errors) |e| {
        allocator.free(e.instance_ptr);
        allocator.free(e.schema_ptr);
        allocator.free(e.keyword);
        allocator.free(e.message);
    }
    allocator.free(result.errors);
}

// ASR-021 / GAP-002 (validation bypass): a self-referential {"$ref":"#"} schema
// that exceeds max_ref_depth must FAIL CLOSED. Before the fix, validateNode did a
// bare `return` on depth exceed, so the instance was reported VALID (fail-open).
// Validation now ends with an error: there is no verdict.
test "ASR-021: exceeding the \\$ref depth is an error" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"$ref\":\"#\"}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    try std.testing.expectError(error.DepthLimit, validate(allocator, &compiled, .null, .{}));
    try std.testing.expectError(error.DepthLimit, validate(allocator, &compiled, .null, .{ .max_ref_depth = 4 }));
}

// ASR-021 (regression guard): a normal, shallow $ref chain that resolves within
// the depth limit must still validate correctly -- only the EXCEEDED case changed
// from a verdict to an error. Here $ref points at a $defs subschema and the instance is
// validated against it (valid case passes, invalid case fails on `type`).
test "ASR-021: shallow \\$ref chain within depth limit still validates" {
    const allocator = std.testing.allocator;

    const schema_json =
        \\{"$defs":{"str":{"type":"string"}},"$ref":"#/$defs/str"}
    ;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Valid: a string satisfies the referenced subschema.
    {
        const inst_json = "\"hello\"";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(result.ok);
    }

    // Invalid: a number fails the referenced subschema -- on `type`, not depth.
    {
        const inst_json = "42";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(!result.ok);
        try std.testing.expectEqualStrings("type", result.errors[0].keyword);
    }
}

// ASR-021 (regression guard): a recursive schema validating finite data that
// terminates BELOW the depth limit must still pass. A linked-list node whose
// `next` is either null or another node; the data nests only a few levels deep,
// far under max_ref_depth, so the limit is not reached.
test "ASR-021: finite recursive \\$ref data within depth limit validates" {
    const allocator = std.testing.allocator;

    const schema_json =
        \\{"type":"object","properties":{"next":{"anyOf":[{"type":"null"},{"$ref":"#"}]}}}
    ;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Three levels of nesting, terminating in null -- well within depth 64.
    const inst_json =
        \\{"next":{"next":{"next":null}}}
    ;
    var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
    defer inst_doc.deinit();

    const result = try validate(allocator, &compiled, inst_doc.root, .{});
    defer freeReport(allocator, result);
    try std.testing.expect(result.ok);
}

// QUAL-015 (correctness): integer keywords expressed with an exponent (e.g.
// minItems:1e1 == 10) must honor exp10. Before the fix parseIntKeyword read only
// `digits`, so 1e1 parsed as 1 -- a far weaker bound. Now it parses as 10.
test "QUAL-015: minItems as 1e1 enforces a bound of 10, not 1" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"minItems\":1e1}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // 9 items: below the true bound of 10 -> must FAIL.
    {
        const inst_json = "[1,2,3,4,5,6,7,8,9]";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(!result.ok);
    }

    // 10 items: exactly at the bound -> must PASS.
    {
        const inst_json = "[1,2,3,4,5,6,7,8,9,10]";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(result.ok);
    }
}

// QUAL-015: maxLength as 1e1 (==10) enforced on UTF-8 code points. A 10-char
// string passes; an 11-char string fails. Before the fix the bound was 1.
test "QUAL-015: maxLength as 1e1 enforces a bound of 10" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"type\":\"string\",\"maxLength\":1e1}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Exactly 10 characters -> PASS.
    {
        const inst_json = "\"0123456789\"";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(result.ok);
    }

    // 11 characters -> FAIL.
    {
        const inst_json = "\"0123456789A\"";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(!result.ok);
    }
}

// QUAL-015: minLength as 1e1 (==10) must reject strings shorter than 10 and
// accept those at/above the bound.
test "QUAL-015: minLength as 1e1 enforces a bound of 10" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"type\":\"string\",\"minLength\":1e1}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // 9 characters -> FAIL.
    {
        const inst_json = "\"012345678\"";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(!result.ok);
    }

    // 10 characters -> PASS.
    {
        const inst_json = "\"0123456789\"";
        var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
        defer inst_doc.deinit();

        const result = try validate(allocator, &compiled, inst_doc.root, .{});
        defer freeReport(allocator, result);
        try std.testing.expect(result.ok);
    }
}

// QUAL-015: a fractional integer keyword (e.g. minItems:1.5) is not a valid
// non-negative integer, and must not become a wrong bound or none.
test "QUAL-015: fractional integer keyword is an error (not a wrong bound)" {
    try std.testing.expectEqual(
        @as(?json.ErrorCode, .SchemaInvalid),
        try compileCode(std.testing.allocator, "{\"minItems\":1.5}", .{}, null),
    );
}

// QUAL-015: a plain (no-exponent) integer keyword still parses exactly as before.
// Guards against regressing the common path.
test "QUAL-015: plain integer keyword unchanged" {
    const allocator = std.testing.allocator;

    const schema_json = "{\"minItems\":3,\"maxItems\":5}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    try std.testing.expectEqual(@as(?u64, 3), compiled.root.min_items);
    try std.testing.expectEqual(@as(?u64, 5), compiled.root.max_items);
}

// =============================================================================
// NQUAL: structural recursion cap (defense-in-depth)
//
// `compileNode` / `validateNode` recurse over structural keywords
// (`properties`/`items`/`allOf`/...). The existing `depth` param only bounds
// `$ref` traversal, so a caller that hand-builds a pathologically deep schema
// `Value` tree (bypassing the parser's nesting cap) could overflow the native
// stack. The structural cap (`max_schema_depth`) makes such input fail cleanly:
// a compile error at compile time, a fail-closed validation error at validate
// time. These tests build trees DEEPER than the cap with the leak-detecting
// testing allocator (and free them themselves) to prove no crash and no leak.
// =============================================================================

/// Build a `levels`-deep nested `{"properties":{"x": <deeper>}}` schema Value
/// tree, all strings/containers duped from `allocator`. Innermost value is an
/// empty object schema `{}`. Each nesting level costs exactly one extra
/// `compileNode` recursion. Free with `freeSchemaValue(allocator, ...)`.
fn buildDeepPropertiesSchema(allocator: std.mem.Allocator, levels: usize) !Value {
    var current: Value = .{ .obj = try allocator.alloc(Member, 0) };
    var i: usize = 0;
    while (i < levels) : (i += 1) {
        const inner = try allocator.alloc(Member, 1);
        inner[0] = .{ .k = try allocator.dupe(u8, "x"), .v = current };
        const outer = try allocator.alloc(Member, 1);
        outer[0] = .{ .k = try allocator.dupe(u8, "properties"), .v = .{ .obj = inner } };
        current = .{ .obj = outer };
    }
    return current;
}

/// Recursively free a hand-built schema Value tree (mirror of the builders
/// above): frees duped keys, arrays, and object member slices.
fn freeSchemaValue(allocator: std.mem.Allocator, v: Value) void {
    switch (v) {
        .str => |s| allocator.free(s),
        .arr => |arr| {
            for (arr) |item| freeSchemaValue(allocator, item);
            allocator.free(arr);
        },
        .obj => |obj| {
            for (obj) |m| {
                allocator.free(m.k);
                freeSchemaValue(allocator, m.v);
            }
            allocator.free(obj);
        },
        else => {},
    }
}

test "NQUAL: compile of schema deeper than max_schema_depth returns SchemaLimit (no crash)" {
    const allocator = std.testing.allocator;

    // Deeper than the structural cap so compileNode trips the guard mid-recursion.
    const deep_root = try buildDeepPropertiesSchema(allocator, max_schema_depth + 50);
    defer freeSchemaValue(allocator, deep_root);

    // Wrap in a Document with a throwaway arena (compile doesn't touch the
    // document arena; the root Value is the only thing read).
    var doc = json.Document{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .root = deep_root,
    };
    defer doc.arena.deinit();

    var err = json.ParseError.init();
    const result = compile(allocator, &doc, .{}, null, &err);
    try std.testing.expectError(error.JsonParse, result);
    try std.testing.expectEqual(json.ErrorCode.SchemaLimit, err.code);
}

test "NQUAL: schema within max_schema_depth compiles and validates normally" {
    const allocator = std.testing.allocator;

    // Comfortably within the cap: must compile AND validate cleanly. This proves
    // the cap never affects legitimate (even fairly deep) schemas.
    const deep_root = try buildDeepPropertiesSchema(allocator, 100);
    defer freeSchemaValue(allocator, deep_root);

    var doc = json.Document{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .root = deep_root,
    };
    defer doc.arena.deinit();

    var err = json.ParseError.init();
    var compiled = try compile(allocator, &doc, .{}, null, &err);
    defer compiled.deinit();

    // A matching nested instance validates without error.
    const inst_json = "{\"x\":{\"x\":{\"x\":{}}}}";
    var inst_doc = try json.parse(allocator, inst_json, .{}, &err);
    defer inst_doc.deinit();

    const result = try validate(allocator, &compiled, inst_doc.root, .{});
    defer freeReport(allocator, result);
    try std.testing.expect(result.ok);
}

test "NQUAL: validation structural depth over max_schema_depth fails closed (no crash)" {
    const allocator = std.testing.allocator;

    // A self-referential schema `{"properties":{"x":{"$ref":"#"}}}` compiles
    // shallow (a couple of nodes) but validates as deep as the *instance*. Per
    // instance level the validator does a `properties` descent (sdepth+1) AND a
    // `$ref` hop (sdepth+1, depth+1) -- so the STRUCTURAL counter (sdepth) grows
    // ~2x as fast as the `$ref` counter (depth). With `max_ref_depth` raised well
    // above the structural cap, the structural guard (`sdepth > max_schema_depth`)
    // trips FIRST, exercising the new fail-closed branch independently of the
    // pre-existing ref-depth guard. A deep instance drives it past the cap.
    const schema_json = "{\"properties\":{\"x\":{\"$ref\":\"#\"}}}";
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();

    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // Build a deep `{"x":{"x":{...}}}` instance: ~2 structural recursions per
    // level, so > max_schema_depth/2 levels guarantees sdepth exceeds the cap.
    const inst_root = try buildDeepXInstance(allocator, max_schema_depth);
    defer freeSchemaValue(allocator, inst_root);

    // Raise the ref-depth cap above the structural cap so the structural guard
    // is the one that trips.
    const opts = SchemaOptions{ .max_ref_depth = max_schema_depth * 4, .max_errors = 8 };
    try std.testing.expectError(error.DepthLimit, validate(allocator, &compiled, inst_root, opts));
}

/// Build a `levels`-deep nested `{"x":{"x": ... {"x": null} ... }}` instance
/// Value tree. Free with `freeSchemaValue(allocator, ...)`.
fn buildDeepXInstance(allocator: std.mem.Allocator, levels: usize) !Value {
    var current: Value = .null;
    var i: usize = 0;
    while (i < levels) : (i += 1) {
        const members = try allocator.alloc(Member, 1);
        members[0] = .{ .k = try allocator.dupe(u8, "x"), .v = current };
        current = .{ .obj = members };
    }
    return current;
}

test "SONNY-2768: pointer %XX decoding takes exactly two hex digits" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a%b", decodePointerSegment("a%25b", &buf));
    try std.testing.expectEqualStrings("aJb", decodePointerSegment("a%4ab", &buf));
    // A sign or separator is not a hex digit, so the '%' stays literal.
    try std.testing.expectEqualStrings("a%+1b", decodePointerSegment("a%+1b", &buf));
    try std.testing.expectEqualStrings("a%_1b", decodePointerSegment("a%_1b", &buf));
    try std.testing.expectEqualStrings("a%-0b", decodePointerSegment("a%-0b", &buf));
}

test "SONNY-2780: percent escape at the end of a pointer segment" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("key/", decodePointerSegment("key%2F", &buf));
    try std.testing.expectEqualStrings("%", decodePointerSegment("%25", &buf));
    try std.testing.expectEqualStrings("%2", decodePointerSegment("%2", &buf));
}

// =============================================================================
// SONNY-8483: patterns
// =============================================================================

/// Compile `schema_json`, validate `instance` against it and return the
/// report's verdict.
fn verdict(schema_json: []const u8, instance: Value, opts: SchemaOptions) !bool {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();
    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();
    var report = try validate(allocator, &compiled, instance, opts);
    defer report.deinit(allocator);
    return report.ok;
}

test "SONNY-8483: a pattern with a class escape rejects what it forbids" {
    const schema_json =
        \\{"pattern":"^[^\\s<>]+$"}
    ;
    try std.testing.expect(try verdict(schema_json, .{ .str = "plain" }, .{}));
    try std.testing.expect(!try verdict(schema_json, .{ .str = "two words" }, .{}));
}

test "SONNY-8483: a pattern the engine cannot execute makes the schema invalid" {
    const allocator = std.testing.allocator;
    const schemas = [_][]const u8{
        \\{"pattern":"^(?!admin)"}
        ,
        \\{"pattern":"^\\p{L}+$"}
        ,
        \\{"patternProperties":{"(a)\\1":false}}
        ,
        \\{"pattern":"[abc"}
        ,
    };
    for (schemas) |schema_json| {
        var err = json.ParseError.init();
        var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
        defer schema_doc.deinit();
        if (compile(allocator, &schema_doc, .{}, null, &err)) |compiled_const| {
            var compiled = compiled_const;
            compiled.deinit();
            std.debug.print("compiled: {s}\n", .{schema_json});
            return error.TestExpectedError;
        } else |e| {
            try std.testing.expectEqual(error.JsonParse, e);
            try std.testing.expectEqual(json.ErrorCode.SchemaInvalid, err.code);
        }
    }
}

fn resolveInvalidPatternSchema(_: *anyopaque, _: []const u8, a: std.mem.Allocator) anyerror![]const u8 {
    return a.dupe(u8,
        \\{"pattern":"(?!x)"}
    );
}

test "SONNY-8483: an external schema that does not compile fails the compilation" {
    const allocator = std.testing.allocator;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator,
        \\{"$ref":"https://example.org/ext"}
    , .{}, &err);
    defer schema_doc.deinit();

    var ctx: u8 = 0;
    const resolver: Resolver = .{ .ctx = &ctx, .resolve = resolveInvalidPatternSchema };
    try std.testing.expectError(error.JsonParse, compile(allocator, &schema_doc, .{}, resolver, &err));
    try std.testing.expectEqual(json.ErrorCode.SchemaInvalid, err.code);
}

// =============================================================================
// SONNY-8483: a limit or an allocation failure is not a verdict
// =============================================================================

/// Every place where a subschema's failure is not simply a failure. `SUB` is
/// the subschema that cannot be evaluated; the instance is `INST` or `[INST]`.
const undecidable_schemas = [_][]const u8{
    \\SUB
    ,
    \\{"not":SUB}
    ,
    \\{"not":{"not":SUB}}
    ,
    \\{"if":SUB,"then":false}
    ,
    \\{"if":SUB,"else":true}
    ,
    \\{"anyOf":[SUB,true]}
    ,
    \\{"oneOf":[SUB,true]}
    ,
    \\{"allOf":[{"not":SUB}]}
    ,
    \\{"contains":SUB,"minContains":0}
    ,
};

/// Wrap `sub` into each schema above and run `check(schema_json, instance)`.
fn forEachUndecidable(sub: []const u8, instance: Value, comptime check: fn ([]const u8, Value) anyerror!void) !void {
    const allocator = std.testing.allocator;
    for (undecidable_schemas) |template| {
        const schema_json = try std.mem.replaceOwned(u8, allocator, template, "SUB", sub);
        defer allocator.free(schema_json);
        var items = [_]Value{instance};
        const inst: Value = if (std.mem.indexOf(u8, template, "contains") != null) .{ .arr = &items } else instance;
        check(schema_json, inst) catch |e| {
            std.debug.print("schema: {s}\n", .{schema_json});
            return e;
        };
    }
}

const few_steps: SchemaOptions = .{ .regex_max_steps = 100 };

test "SONNY-8483: an exhausted regex budget fails the whole validation" {
    const check = struct {
        fn run(schema_json: []const u8, inst: Value) anyerror!void {
            try std.testing.expectError(error.RegexLimit, verdict(schema_json, inst, few_steps));
        }
    }.run;
    // The forbidden text follows padding that uses up the budget.
    const padded = " " ** 2000 ++ "<script";
    try forEachUndecidable("{\"pattern\":\"<script\"}", .{ .str = padded }, check);

    // Long property names: patternProperties, and additionalProperties, which
    // asks the same patterns whether a property is covered.
    var members = [_]Member{.{ .k = padded, .v = .null }};
    try forEachUndecidable("{\"patternProperties\":{\"<script\":false}}", .{ .obj = &members }, check);
    try forEachUndecidable("{\"propertyNames\":{\"pattern\":\"<script\"}}", .{ .obj = &members }, check);
}

test "SONNY-8483: max_errors = 0 still reports an invalid instance" {
    try std.testing.expect(!try verdict("{\"type\":\"string\"}", .null, .{ .max_errors = 0 }));
    try std.testing.expect(!try verdict("{\"not\":{\"type\":\"null\"}}", .null, .{ .max_errors = 0 }));
    try std.testing.expect(try verdict("{\"not\":{\"type\":\"string\"}}", .null, .{ .max_errors = 0 }));
}

fn validateRejects(a: std.mem.Allocator, compiled: *const CompiledSchema, inst: Value) !void {
    var report = try validate(a, compiled, inst, .{});
    defer report.deinit(a);
    try std.testing.expect(!report.ok);
}

test "SONNY-8483: running out of memory is an error, never a verdict" {
    const allocator = std.testing.allocator;
    const schema_json =
        \\{"$id":"https://example.org/root","$defs":{"bad":{"$id":"bad","$anchor":"b","pattern":"^x"}},
        \\"not":{"anyOf":[{"$ref":"bad"},{"$ref":"bad#b"},{"properties":{"k":{"not":{"$ref":"bad"}}}}]}}
    ;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(allocator, schema_json, .{}, &err);
    defer schema_doc.deinit();
    var compiled = try compile(allocator, &schema_doc, .{}, null, &err);
    defer compiled.deinit();

    // "x" matches the first branch, so `not` rejects it; no failed allocation
    // may turn that into a valid report.
    try std.testing.checkAllAllocationFailures(allocator, validateRejects, .{ &compiled, Value{ .str = "x" } });
    var members = [_]Member{.{ .k = "k", .v = .{ .str = "y" } }};
    try std.testing.checkAllAllocationFailures(allocator, validateRejects, .{ &compiled, Value{ .obj = &members } });
}

test "SONNY-8483: nested contexts and references share one step budget" {
    const a = std.testing.allocator;
    // Every definition refers to the next one twice.
    inline for (.{ "allOf", "anyOf", "oneOf" }) |keyword| {
        var schema_json: std.Io.Writer.Allocating = .init(a);
        defer schema_json.deinit();
        const w = &schema_json.writer;
        try w.writeAll("{\"not\":{\"$ref\":\"#/$defs/a0\"},\"$defs\":{");
        for (0..18) |i| try w.print("\"a{d}\":{{\"" ++ keyword ++ "\":[{{\"$ref\":\"#/$defs/a{d}\"}},{{\"$ref\":\"#/$defs/a{d}\"}}]}},", .{ i, i + 1, i + 1 });
        try w.writeAll("\"a18\":true}}");
        const limited = verdict(schema_json.written(), .null, .{ .max_validation_steps = 1_000_000 });
        try std.testing.expectError(error.ValidationLimit, limited);
    }
}

test "SONNY-8483: a large pattern costs no more than its steps on each string" {
    const a = std.testing.allocator;
    var strings = [_]Value{.{ .str = "" }} ** 10_000;
    const inst: Value = .{ .arr = &strings };
    // Memory for matching is allocated once, not for each string.
    var counting = std.testing.FailingAllocator.init(a, .{});
    var err = json.ParseError.init();
    var schema_doc = try json.parse(a, "{\"items\":{\"pattern\":\"^(a{1000}){50}$\",\"type\":\"string\"}}", .{}, &err);
    defer schema_doc.deinit();
    var compiled = try compile(a, &schema_doc, .{}, null, &err);
    defer compiled.deinit();
    var report = try validate(counting.allocator(), &compiled, inst, .{ .max_validation_steps = 1_000_000 });
    defer report.deinit(a);
    try std.testing.expect(!report.ok);
    try std.testing.expect(counting.allocated_bytes < 10 * 1024 * 1024);
}

test "SONNY-8483: matches share the step budget, and each has its own" {
    var strings = [_]Value{.{ .str = "a" ** 100 }} ** 1000;
    const schema_json =
        \\{"items":{"pattern":"a+b"}}
    ;
    const limited = verdict(schema_json, .{ .arr = &strings }, .{ .max_validation_steps = 100_000 });
    try std.testing.expectError(error.ValidationLimit, limited);
    try std.testing.expectError(error.RegexLimit, verdict(schema_json, .{ .arr = strings[0..1] }, .{ .regex_max_steps = 100 }));
}

test "SONNY-8483: the step budget covers comparisons" {
    const a = std.testing.allocator;
    var schema_json: std.Io.Writer.Allocating = .init(a);
    defer schema_json.deinit();
    const w = &schema_json.writer;
    try w.writeAll("{\"items\":{\"enum\":[0");
    for (0..2000) |i| try w.print(",\"{d}\"", .{i});
    try w.writeAll("]}}");
    var items = [_]Value{.{ .bool = true }} ** 2000;
    const limited = verdict(schema_json.written(), .{ .arr = &items }, .{ .max_validation_steps = 1_000_000 });
    try std.testing.expectError(error.ValidationLimit, limited);
}

test "SONNY-8483: ordinary large documents validate with the default options" {
    const a = std.testing.allocator;
    const schema_json =
        \\{"type":"array","uniqueItems":true,"items":{"type":"object","required":["id","name","tags"],
        \\"properties":{"id":{"type":"integer","minimum":0},"name":{"type":"string","maxLength":40,"pattern":"^[a-z]+ [0-9]+$"},
        \\"tags":{"type":"array","items":{"enum":["a","b","c"]},"uniqueItems":true},"kind":{"anyOf":[{"const":"x"},{"const":"y"}]}},
        \\"additionalProperties":false}}
    ;
    var instance: std.Io.Writer.Allocating = .init(a);
    defer instance.deinit();
    const w = &instance.writer;
    // 100,000 objects would take a while in a debug build.
    const count = 20_000;
    for (0..count) |i| {
        try w.print("{c}{{\"id\":{d},\"name\":\"name {d}\",\"tags\":[\"a\",\"c\"],\"kind\":\"y\"}}", .{ @as(u8, if (i == 0) '[' else ','), i, i });
    }
    try w.writeAll("]");
    var err = json.ParseError.init();
    var doc = try json.parse(a, instance.written(), .{}, &err);
    defer doc.deinit();
    // A fifth of the default, for a fifth of the objects
    try std.testing.expect(try verdict(schema_json, doc.root, .{ .max_validation_steps = (SchemaOptions{}).max_validation_steps / 5 }));
}

test "SONNY-8483: unique items are compared by value" {
    const a = std.testing.allocator;
    const cases = [_]struct { items: []const u8, unique: bool }{
        .{ .items = "[1,2,\"1\",null,false,0,[],{},\"\"]", .unique = true },
        .{ .items = "[{\"a\":1,\"b\":2},3,{\"b\":2,\"a\":1}]", .unique = false },
        .{ .items = "[{\"a\":1,\"b\":2},{\"a\":2,\"b\":1}]", .unique = true },
        .{ .items = "[0,1,-0.0e5]", .unique = false },
        .{ .items = "[1.0,2,1]", .unique = false },
        .{ .items = "[100,2,1e2]", .unique = false },
        .{ .items = "[1,10,-1,0.1]", .unique = true },
        .{ .items = "[[1,2],[2,1]]", .unique = true },
        .{ .items = "[[1,[2]],[1,[2]]]", .unique = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("items: {s}\n", .{case.items});
        var err = json.ParseError.init();
        var doc = try json.parse(a, case.items, .{}, &err);
        defer doc.deinit();
        // The pairwise comparison decides what is right.
        var unique = true;
        for (doc.root.arr, 1..) |x, next| for (doc.root.arr[next..]) |y| {
            if (x.eql(y)) unique = false;
        };
        try std.testing.expectEqual(case.unique, unique);
        try std.testing.expectEqual(unique, try verdict("{\"uniqueItems\":true}", doc.root, .{}));
    }
}

/// Compile `schema_json` and return the code of the error, if any.
fn compileCode(a: std.mem.Allocator, schema_json: []const u8, opts: SchemaOptions, resolver: ?Resolver) !?json.ErrorCode {
    var err = json.ParseError.init();
    var doc = try json.parse(std.testing.allocator, schema_json, .{}, &err);
    defer doc.deinit();
    var compiled = compile(a, &doc, opts, resolver, &err) catch |e| switch (e) {
        error.JsonParse => return err.code,
        else => |other| return other,
    };
    compiled.deinit();
    return null;
}

test "SONNY-8483: the patterns of a schema share one budget" {
    const a = std.testing.allocator;
    const entry = "{\"pattern\":\"(a{1000}){99}\"}";
    const schema_json = "{\"allOf\":[" ++ entry ++ ("," ++ entry) ** 999 ++ "]}";
    // The limit applies before 256 MiB are in use.
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 256 * 1024 * 1024 };
    defer std.debug.assert(limited.deinit() == .ok);
    try std.testing.expectEqual(.SchemaLimit, try compileCode(limited.allocator(), schema_json, .{}, null));
    try std.testing.expectEqual(null, try compileCode(a, entry, .{}, null));
}

test "SONNY-8483: external schemas share the limits of the schema" {
    const a = std.testing.allocator;
    const Serve = struct {
        fn resolve(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
            // Each refers to the next one.
            const i = try std.fmt.parseInt(usize, uri["https://a.example/".len..], 10);
            return std.fmt.allocPrint(alloc, "{{\"$id\":\"{s}\",\"pattern\":\"(a{{1000}}){{9}}\",\"not\":{{\"$ref\":\"https://a.example/{d}\"}}}}", .{ uri, (i + 1) % 50 });
        }
    };
    var unused: u8 = 0;
    const resolver: Resolver = .{ .ctx = &unused, .resolve = Serve.resolve };
    const schema_json = "{\"$ref\":\"https://a.example/0\"}";
    try std.testing.expectEqual(null, try compileCode(a, schema_json, .{}, resolver));
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, schema_json, .{ .max_schema_work = 1_000_000 }, resolver));
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, schema_json, .{ .max_schema_bytes = 3000 }, resolver));
}

test "SONNY-8483: max_schema_bytes limits the size of a schema" {
    const a = std.testing.allocator;
    const schema_json = "{\"const\":\"" ++ "x" ** 1000 ++ "\"}";
    try std.testing.expectEqual(null, try compileCode(a, schema_json, .{ .max_schema_bytes = schema_json.len }, null));
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, schema_json, .{ .max_schema_bytes = 1000 }, null));
}

test "SONNY-8483: ordinary large schemas compile with the default options" {
    const a = std.testing.allocator;
    var schema_json: std.Io.Writer.Allocating = .init(a);
    defer schema_json.deinit();
    const w = &schema_json.writer;
    // 2,000 definitions with ten properties each, 6,000 patterns
    try w.writeAll("{\"$defs\":{\"last\":true");
    for (0..2000) |i| {
        try w.print(",\"Definition{d}\":{{\"type\":\"object\",\"properties\":{{\"p\":true", .{i});
        for (0..10) |j| {
            try w.print(",\"property{d}\":{{\"description\":\"A property of the definition\",\"type\":\"string\"", .{j});
            if (j % 4 == 0) try w.writeAll(",\"pattern\":\"^[a-z][a-z0-9-]{0,62}(/[a-z]+)?$\"");
            try w.writeAll("}");
        }
        try w.writeAll("}}");
    }
    try w.writeAll("}}");
    try std.testing.expectEqual(null, try compileCode(a, schema_json.written(), .{}, null));
}

test "SONNY-8483: a chain of external schemas is limited in number" {
    const a = std.testing.allocator;
    const Serve = struct {
        fn resolve(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
            const i = try std.fmt.parseInt(usize, uri["https://a.example/".len..], 10);
            if (i == 1000) return alloc.dupe(u8, "{\"$id\":\"https://a.example/1000\"}");
            return std.fmt.allocPrint(alloc, "{{\"$id\":\"{s}\",\"not\":{{\"$ref\":\"https://a.example/{d}\"}}}}", .{ uri, i + 1 });
        }
    };
    var unused: u8 = 0;
    const resolver: Resolver = .{ .ctx = &unused, .resolve = Serve.resolve };
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, "{\"$ref\":\"https://a.example/0\"}", .{}, resolver));
    try std.testing.expectEqual(null, try compileCode(a, "{\"$ref\":\"https://a.example/1\"}", .{}, resolver));
}

test "SONNY-8483: pointers to long names are not truncated" {
    const a = std.testing.allocator;
    const long = "n" ** 300;
    // The names agree in more than 256 bytes. "<long>" cut off is a name too.
    const defs = "{\"$defs\":{\"" ++ long ++ "/a\":{\"type\":\"string\"},\"" ++ long ++ "/b\":{\"type\":\"null\"}," ++
        "\"" ++ long[0..256] ++ "\":true},\"properties\":{\"" ++ long ++ "\":{\"type\":\"boolean\"}},\"$ref\":\"#";
    const cases = [_]struct { ref: []const u8, accepts: Value }{
        .{ .ref = "/$defs/" ++ long ++ "~1a", .accepts = .{ .str = "x" } },
        .{ .ref = "/$defs/" ++ long ++ "%7E1b", .accepts = .null },
        .{ .ref = "/properties/" ++ long, .accepts = .{ .bool = true } },
    };
    for (cases) |case| {
        const schema_json = try std.fmt.allocPrint(a, "{s}{s}\"}}", .{ defs, case.ref });
        defer a.free(schema_json);
        for ([_]Value{ .null, .{ .str = "x" }, .{ .bool = true } }) |inst| {
            try std.testing.expectEqual(inst.eql(case.accepts), try verdict(schema_json, inst, .{}));
        }
    }
}

test "SONNY-8483: pointers reach every keyword that holds schemas" {
    const refs = [_][]const u8{
        "/$defs/s",       "/properties/s",       "/patternProperties/%5Es~1", "/dependentSchemas/s",
        "/prefixItems/1", "/$defs/deep/allOf/1", "/$defs/deep/anyOf/1",       "/$defs/deep/oneOf/1",
        "/items",
    };
    for (refs) |ref| {
        var buf: [1024]u8 = undefined;
        // None of the keywords but $ref applies to a boolean.
        const schema_json = try std.fmt.bufPrint(&buf,
            \\{{"$ref":"#{s}","$defs":{{"s":{{"const":true}},"deep":{{"allOf":[true,{{"const":true}}],
            \\"anyOf":[true,{{"const":true}}],"oneOf":[true,{{"const":true}}]}}}},"properties":{{"s":{{"const":true}}}},
            \\"patternProperties":{{"^s/":{{"const":true}}}},"dependentSchemas":{{"s":{{"const":true}}}},
            \\"prefixItems":[true,{{"const":true}}],"items":{{"const":true}}}}
        , .{ref});
        errdefer std.debug.print("ref: {s}\n", .{ref});
        try std.testing.expect(!try verdict(schema_json, .{ .bool = false }, .{}));
        try std.testing.expect(try verdict(schema_json, .{ .bool = true }, .{}));
    }
}

/// Serves the schemas that the reference tests refer to.
const ref_test_resolver: Resolver = .{ .ctx = @ptrCast(@constCast(&{})), .resolve = resolveRefTest };

fn resolveRefTest(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
    const schemas = [_][2][]const u8{
        .{
            "https://a.example/plain.json",
            \\{"$ref":"#/$defs/s","$defs":{"s":{"$anchor":"here","type":"string"},"a:b":{"type":"null"}}}
        },
        .{
            "https://a.example/broken.json",
            \\{"$ref":"#/$defs/missing"}
        },
        .{ "https://a.example/not-json", "{" },
    };
    for (schemas) |schema| if (std.mem.eql(u8, uri, schema[0])) return alloc.dupe(u8, schema[1]);
    return error.NotFound;
}

test "SONNY-8483: a reference that leads to no schema does not compile" {
    const a = std.testing.allocator;
    const schemas = [_][]const u8{
        \\{"$ref":"#/$defs/missing"}
        ,
        \\{"$ref":"#/$defs/a/","$defs":{"a":true}}
        ,
        \\{"$ref":"#/allOf/01","allOf":[true,true]}
        ,
        \\{"$ref":"#/const","const":{}}
        ,
        \\{"$ref":"#missing"}
        ,
        \\{"$ref":"#here","$defs":{"other":{"$id":"https://a.example/other","$anchor":"here"}}}
        ,
        \\{"$dynamicRef":"#missing"}
        ,
        \\{"$dynamicRef":"#/$defs/missing"}
        ,
        \\{"$recursiveRef":"#"}
        ,
        \\{"$ref":"https://a.example/unknown.json"}
        ,
        \\{"$ref":"https://a.example/not-json"}
        ,
        \\{"$ref":"https://a.example/plain.json#/$defs/missing"}
        ,
        \\{"$ref":"https://a.example/plain.json#missing"}
        ,
        \\{"$dynamicRef":"https://a.example/plain.json#missing"}
        ,
        \\{"$ref":"https://a.example/broken.json"}
        ,
        \\{"$ref":"relative.json"}
        ,
        \\{"properties":{"a":{"not":{"items":{"$ref":"#/$defs/missing"}}}}}
    };
    for (schemas) |schema_json| {
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        try std.testing.expectEqual(.RefUnresolved, try compileCode(a, schema_json, .{}, ref_test_resolver));
        try std.testing.expectEqual(.RefUnresolved, try compileCode(a, schema_json, .{}, null));
    }
    // Not a reference at all
    try std.testing.expectEqual(.SchemaInvalid, try compileCode(a, "{\"$ref\":1}", .{}, null));
    try std.testing.expectEqual(.SchemaInvalid, try compileCode(a, "{\"$dynamicRef\":null}", .{}, null));
}

test "SONNY-8483: references lead to the schema they name" {
    const a = std.testing.allocator;
    // Each accepts a string and rejects null.
    const schemas = [_][]const u8{
        \\{"$ref":"#/definitions/s","definitions":{"s":{"type":"string"}}}
        ,
        \\{"$ref":"#s","$defs":{"x":{"$anchor":"s","type":"string"}}}
        ,
        \\{"$ref":"#s","$defs":{"x":{"$dynamicAnchor":"s","type":"string"}}}
        ,
        \\{"$dynamicRef":"#s","$defs":{"x":{"$anchor":"s","type":"string"}}}
        ,
        \\{"$dynamicRef":"#/$defs/x","$defs":{"x":{"type":"string"}}}
        ,
        \\{"$ref":"#s","$defs":{"o":{"$id":"https://a.example/o","$anchor":"s","type":"null"},"x":{"$anchor":"s","type":"string"}}}
        ,
        \\{"$ref":"https://a.example/o#s","$defs":{"o":{"$id":"https://a.example/o","$anchor":"s","type":"string"},"x":{"$anchor":"s"}}}
        ,
        \\{"$id":"https://a.example/root","type":"string","$defs":{"x":{"$ref":""}}}
        ,
        \\{"$id":"urn:uuid:0a0a0a0a-0000-0000-0000-000000000000","$ref":"#/$defs/s","$defs":{"s":{"type":"string"}}}
        ,
        \\{"$ref":"https://a.example/plain.json"}
        ,
        \\{"$ref":"https://a.example/plain.json#here"}
        ,
        \\{"$dynamicRef":"https://a.example/plain.json#here"}
        ,
        \\{"$id":"https://a.example/root","$ref":"plain.json#/$defs/s","not":{"$ref":"plain.json#/$defs/a:b"}}
    };
    for (schemas) |schema_json| {
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        var err = json.ParseError.init();
        var schema_doc = try json.parse(a, schema_json, .{}, &err);
        defer schema_doc.deinit();
        var compiled = try compile(a, &schema_doc, .{}, ref_test_resolver, &err);
        defer compiled.deinit();
        for ([_]Value{ .{ .str = "x" }, .null }) |inst| {
            var report = try validate(a, &compiled, inst, .{});
            defer report.deinit(a);
            try std.testing.expectEqual(inst == .str, report.ok);
        }
    }
}

test "SONNY-8483: validation stops at a reference that leads to no schema" {
    const a = std.testing.allocator;
    var err = json.ParseError.init();
    var schema_doc = try json.parse(a, "{\"not\":{\"$ref\":\"#\"}}", .{}, &err);
    defer schema_doc.deinit();
    var compiled = try compile(a, &schema_doc, .{}, null, &err);
    defer compiled.deinit();
    compiled.root.not.?.ref_node = null;
    try std.testing.expectError(error.RefUnresolved, validate(a, &compiled, .null, .{}));
}

test "SONNY-8483: identifiers and references work under every keyword" {
    const a = std.testing.allocator;
    // `@` stands for a schema.
    const keywords = [_][]const u8{
        "\"$defs\":{\"k\":@}",             "\"definitions\":{\"k\":@}",      "\"properties\":{\"k\":@}",
        "\"patternProperties\":{\"k\":@}", "\"dependentSchemas\":{\"k\":@}", "\"prefixItems\":[true,@]",
        "\"allOf\":[true,@]",              "\"anyOf\":[true,@]",             "\"oneOf\":[true,@]",
        "\"items\":@",                     "\"additionalProperties\":@",     "\"contains\":@",
        "\"not\":@",                       "\"if\":@",                       "\"then\":@",
        "\"else\":@",                      "\"propertyNames\":@",            "\"unevaluatedItems\":@",
        "\"unevaluatedProperties\":@",
    };
    const cases = [_]struct { schema: []const u8, ref: []const u8, code: ?json.ErrorCode }{
        .{ .schema = "{\"$id\":\"http://e/id\"}", .ref = "http://e/id", .code = null },
        .{ .schema = "{\"$anchor\":\"n\"}", .ref = "#n", .code = null },
        .{ .schema = "{\"$dynamicAnchor\":\"n\"}", .ref = "#n", .code = null },
        .{ .schema = "{\"$id\":\"http://e/d/\",\"$ref\":\"t\",\"$defs\":{\"t\":{\"$id\":\"http://e/d/t\"}}}", .ref = "#", .code = null },
        .{ .schema = "{\"$ref\":\"#/$defs/missing\"}", .ref = "#", .code = .RefUnresolved },
        .{ .schema = "{\"$dynamicRef\":\"#missing\"}", .ref = "#", .code = .RefUnresolved },
        .{ .schema = "{\"$ref\":\"https://a.example/plain.json\"}", .ref = "#", .code = null },
        .{ .schema = "{\"$ref\":\"https://a.example/broken.json\"}", .ref = "#", .code = .RefUnresolved },
    };
    for (keywords) |keyword| for (cases) |case| {
        const member = try std.mem.replaceOwned(u8, a, keyword, "@", case.schema);
        defer a.free(member);
        const schema_json = try std.fmt.allocPrint(a, "{{\"$ref\":\"{s}\",{s}}}", .{ case.ref, member });
        defer a.free(schema_json);
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        try std.testing.expectEqual(case.code, try compileCode(a, schema_json, .{}, ref_test_resolver));
    };
}

test "SONNY-8483: a reference under patternProperties stays in its resource" {
    const schema_json =
        \\{"$ref":"http://e/","$defs":{"s":true,"e":{"$id":"http://e/",
        \\"$defs":{"s":{"type":"string"}},"patternProperties":{"^x":{"$ref":"#/$defs/s"}}}}}
    ;
    var number = [_]Member{.{ .k = "x", .v = .{ .bool = true } }};
    try std.testing.expect(!try verdict(schema_json, .{ .obj = &number }, .{}));
    number[0].v = .{ .str = "" };
    try std.testing.expect(try verdict(schema_json, .{ .obj = &number }, .{}));
}

test "SONNY-8483: the names of a type are known and different" {
    const a = std.testing.allocator;
    const bad = [_][]const u8{
        "\"int\"", "\"\"", "[\"string\",\"any\"]", "[\"null\",\"null\"]", "[]", "[1]", "1", "null",
    };
    for (bad) |value| {
        const schema_json = try std.fmt.allocPrint(a, "{{\"type\":{s}}}", .{value});
        defer a.free(schema_json);
        errdefer std.debug.print("type: {s}\n", .{value});
        try std.testing.expectEqual(.SchemaInvalid, try compileCode(a, schema_json, .{}, null));
    }

    const names = [_][]const u8{ "null", "boolean", "string", "array", "object", "number", "integer" };
    const accepted = [_][]const u8{ "null", "true", "\"\"", "[]", "{}", "1.5", "10" };
    for (names, 0..) |name, i| for (accepted, 0..) |inst_json, j| {
        const schema_json = try std.fmt.allocPrint(a, "{{\"type\":[\"{s}\"]}}", .{name});
        defer a.free(schema_json);
        var err = json.ParseError.init();
        var inst = try json.parse(a, inst_json, .{}, &err);
        defer inst.deinit();
        // An integer is a number as well.
        const expected = i == j or (i == 5 and j == 6);
        try std.testing.expectEqual(expected, try verdict(schema_json, inst.root, .{}));
    };
}

test "SONNY-8483: the step budget covers the type of long numbers" {
    const a = std.testing.allocator;
    const text = try a.alloc(u8, 100_000);
    defer a.free(text);
    @memset(text, '0');
    text[0] = '1';
    text[1] = '.';
    text[text.len - 1] = '1';
    var err = json.ParseError.init();
    var inst = try json.parse(a, text, .{}, &err);
    defer inst.deinit();
    const schema_json =
        \\{"type":"integer"}
    ;
    try std.testing.expect(!try verdict(schema_json, inst.root, .{}));
    // Apart from the type, one node with a long number takes about 6,300 steps.
    try std.testing.expectError(error.ValidationLimit, verdict(schema_json, inst.root, .{ .max_validation_steps = 7_000 }));
}

test "SONNY-8483: compile resolves each reference once and pays for it" {
    const a = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try text.writer.writeAll("{\"patternProperties\":{");
    for (0..2_000) |i| try text.writer.print("{s}\"{d}\":true", .{ if (i == 0) "" else ",", i });
    try text.writer.writeAll("},\"allOf\":[");
    for (0..2_000) |i| try text.writer.print("{s}{{\"$ref\":\"#/patternProperties/1999\"}}", .{if (i == 0) "" else ","});
    try text.writer.writeAll("]}");
    // 4,000,000 patterns to look at
    try std.testing.expectEqual(null, try compileCode(a, text.written(), .{}, null));
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, text.written(), .{ .max_schema_work = 4_000_000 }, null));
}

/// Serves schemas with the identifiers that the URI names.
fn resolveIdTest(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
    const schemas = [_][2][]const u8{
        .{ "http://other/id", "{\"$defs\":{\"z\":{\"$id\":\"http://main/p\"}}}" },
        .{ "http://other/anchor", "{\"$defs\":{\"z\":{\"$id\":\"http://main/\",\"$anchor\":\"n\"}}}" },
        .{ "http://other/root", "{\"$id\":\"http://main/p\"}" },
        .{ "http://other/own", "{\"$id\":\"http://other/own\",\"$anchor\":\"n\",\"type\":\"string\"}" },
        .{ "http://other/moved", "{\"$id\":\"http://other/new\",\"type\":\"string\"}" },
    };
    for (schemas) |schema| if (std.mem.eql(u8, uri, schema[0])) return alloc.dupe(u8, schema[1]);
    return error.NotFound;
}

test "SONNY-8483: an identifier names one schema" {
    const a = std.testing.allocator;
    const resolver: Resolver = .{ .ctx = @ptrCast(@constCast(&{})), .resolve = resolveIdTest };
    const bad = [_][]const u8{
        \\{"$id":"http://main/","$ref":"http://other/id","properties":{"a":{"$ref":"p"}},"$defs":{"p":{"$id":"p","type":"string"}}}
        ,
        \\{"$id":"http://main/","$ref":"http://other/anchor","$defs":{"p":{"$anchor":"n","type":"string"}}}
        ,
        \\{"$id":"http://main/","$ref":"http://other/root","$defs":{"p":{"$id":"p","type":"string"}}}
        ,
        \\{"$defs":{"a":{"$id":"http://e/a"},"b":{"$id":"http://e/a","type":"null"}}}
        ,
        \\{"$id":"http://e/a","$defs":{"b":{"$id":"a"}}}
        ,
        \\{"$defs":{"a":{"$anchor":"n"},"b":{"$anchor":"n","type":"null"}}}
        ,
        \\{"$defs":{"a":{"$dynamicAnchor":"n"},"b":{"$dynamicAnchor":"n","type":"null"}}}
        ,
        \\{"$defs":{"a":{"$anchor":"n"},"b":{"$dynamicAnchor":"n"}}}
        ,
        \\{"$dynamicAnchor":"n","$defs":{"a":{"$anchor":"n"}}}
    };
    for (bad) |schema_json| {
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        try std.testing.expectEqual(.SchemaInvalid, try compileCode(a, schema_json, .{}, resolver));
    }
    const good = [_][]const u8{
        \\{"$id":"http://main/","$ref":"http://other/own#n","not":{"$ref":"http://other/own"}}
        ,
        \\{"allOf":[{"$ref":"http://other/moved"},{"$ref":"http://other/moved"}]}
        ,
        \\{"$anchor":"n","$dynamicAnchor":"n","$defs":{"a":{"$id":"http://e/a","$anchor":"n"},"b":{"$id":"http://e/b","$anchor":"n"}}}
    };
    for (good) |schema_json| {
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        try std.testing.expectEqual(null, try compileCode(a, schema_json, .{}, resolver));
    }
}

test "SONNY-8483: a dynamic reference leads to the outermost resource entered" {
    const a = std.testing.allocator;
    // `nums` is also entered through `strs`, `decoy` never.
    const schema_json =
        \\{"$id":"http://e/root","$defs":{
        \\"decoy":{"$id":"decoy","$dynamicAnchor":"T","type":"null"},
        \\"list":{"$id":"list","items":{"$dynamicRef":"#T"},"$defs":{"T":{"$dynamicAnchor":"T"}}},
        \\"strs":{"$id":"strs","$ref":"list","properties":{"nums":{"$ref":"nums"}},"$defs":{"T":{"$dynamicAnchor":"T","type":"string"}}},
        \\"nums":{"$id":"nums","$ref":"list","$defs":{"T":{"$dynamicAnchor":"T","type":"integer"}}}},
        \\"properties":{"strs":{"$ref":"strs"},"nums":{"$ref":"nums"},"list":{"$ref":"list"},
        \\"not_strs":{"not":{"$ref":"strs"}}}}
    ;
    const cases = [_]struct { []const u8, bool }{
        .{ "{\"strs\":[\"a\"],\"nums\":[1],\"list\":[1,\"a\",{}]}", true },
        .{ "{\"nums\":[1],\"strs\":[\"a\"]}", true },
        .{ "{\"strs\":[1]}", false },
        .{ "{\"nums\":[\"a\"]}", false },
        .{ "{\"not_strs\":[1]}", true },
        .{ "{\"not_strs\":[\"a\"]}", false },
        .{ "{\"strs\":{\"nums\":[\"a\"]}}", true },
        .{ "{\"strs\":{\"nums\":[1]}}", false },
    };
    for (cases) |case| {
        errdefer std.debug.print("instance: {s}\n", .{case[0]});
        var err = json.ParseError.init();
        var inst = try json.parse(a, case[0], .{}, &err);
        defer inst.deinit();
        try std.testing.expectEqual(case[1], try verdict(schema_json, inst.root, .{}));
    }
}

test "SONNY-8483: numbers that are not finite fail every numeric keyword" {
    const a = std.testing.allocator;
    const keywords = [_][]const u8{
        "\"type\":\"integer\"",      "\"minimum\":-5",   "\"maximum\":1000000000", "\"exclusiveMinimum\":-5",
        "\"exclusiveMaximum\":1e30", "\"multipleOf\":1",
    };
    for (keywords) |keyword| {
        const schema_json = try std.fmt.allocPrint(a, "{{{s}}}", .{keyword});
        defer a.free(schema_json);
        for ([_][]const u8{ "Infinity", "-Infinity", "NaN" }) |text| {
            errdefer std.debug.print("{s} {s}\n", .{ keyword, text });
            var err = json.ParseError.init();
            var inst = try json.parse(a, text, .{ .json5 = true }, &err);
            defer inst.deinit();
            try std.testing.expect(!try verdict(schema_json, inst.root, .{}));
        }
        try std.testing.expect(try verdict(schema_json, .{ .num = .{ .lexeme = "100", .digits = "100", .sign = 1, .exp10 = 0 } }, .{}));
    }

    // They are no bounds either.
    for ([_][]const u8{ "{minimum:NaN}", "{maximum:Infinity}", "{multipleOf:Infinity}", "{minLength:Infinity}", "{maxItems:NaN}" }) |schema_json| {
        var err = json.ParseError.init();
        var doc = try json.parse(a, schema_json, .{ .json5 = true }, &err);
        defer doc.deinit();
        try std.testing.expectError(error.JsonParse, compile(a, &doc, .{}, null, &err));
        try std.testing.expectEqual(.SchemaInvalid, err.code);
    }
}

test "SONNY-8483: equal numbers are not unique however they are written" {
    var items = [_]Value{
        .{ .num = .{ .lexeme = "1e2", .digits = "1", .sign = 1, .exp10 = 2 } },
        .{ .num = .{ .lexeme = "100", .digits = "100", .sign = 1, .exp10 = 0 } },
    };
    try std.testing.expect(!try verdict("{\"uniqueItems\":true}", .{ .arr = &items }, .{}));
}

test "SONNY-8483: a long string gets more steps for a pattern" {
    const a = std.testing.allocator;
    const base64 = try a.alloc(u8, 300_000);
    defer a.free(base64);
    @memset(base64, 'A');
    try std.testing.expect(try verdict("{\"pattern\":\"^[A-Za-z0-9+/]*={0,2}$\"}", .{ .str = base64 }, .{}));
}

test "SONNY-8483: a pattern above a limit is not called invalid" {
    const a = std.testing.allocator;
    const limited = [_][]const u8{
        "^.{1,2000}$", "a{99999999999999999999}", "((a{1000}){1000}){10}", "(" ** 300 ++ "a" ++ ")" ** 300,
    };
    for (limited) |pattern| {
        for (0..2) |i| {
            const schema_json = if (i == 0)
                try std.fmt.allocPrint(a, "{{\"pattern\":\"{s}\"}}", .{pattern})
            else
                try std.fmt.allocPrint(a, "{{\"patternProperties\":{{\"{s}\":true}}}}", .{pattern});
            defer a.free(schema_json);
            errdefer std.debug.print("pattern: {s}\n", .{pattern});
            try std.testing.expectEqual(.SchemaLimit, try compileCode(a, schema_json, .{}, null));
        }
    }
}

test "SONNY-8483: an exceeded depth limit is an error, not a verdict" {
    const check = struct {
        fn run(schema_json: []const u8, inst: Value) anyerror!void {
            try std.testing.expectError(error.DepthLimit, verdict(schema_json, inst, .{}));
        }
    }.run;
    // A $ref that only ever leads to itself.
    try forEachUndecidable(
        \\{"$id":"https://example.org/loop","$ref":"https://example.org/loop"}
    , .null, check);

    // A valid list that is longer than the limit
    const a = std.testing.allocator;
    const list = try buildDeepXInstance(a, 100);
    defer freeSchemaValue(a, list);
    const schema_json =
        \\{"properties":{"x":{"$ref":"#"}}}
    ;
    try std.testing.expectError(error.DepthLimit, verdict(schema_json, list, .{}));
    try std.testing.expect(try verdict(schema_json, list, .{ .max_ref_depth = 100 }));
}

test "SONNY-8483: bounds above the largest integer apply" {
    try std.testing.expect(!try verdict("{\"minLength\":1e30}", .{ .str = "x" }, .{}));
    try std.testing.expect(!try verdict("{\"minItems\":99999999999999999999}", .{ .arr = &.{} }, .{}));
    try std.testing.expect(try verdict("{\"maxLength\":1e30}", .{ .str = "x" }, .{}));
}

test "SONNY-8483: a divisor above 64 bits is a limit" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, "{\"multipleOf\":123456789012345678901234567890}", .{}, null));
    try std.testing.expectEqual(null, try compileCode(a, "{\"multipleOf\":1e30}", .{}, null));
}

test "SONNY-8483: a keyword with a value it cannot have makes the schema invalid" {
    const a = std.testing.allocator;
    // Counts are integers that are not negative, however they are written.
    for ([_][]const u8{
        "minLength",   "maxLength",   "minItems",      "maxItems",
        "minContains", "maxContains", "minProperties", "maxProperties",
    }) |keyword| {
        for ([_]struct { []const u8, ?json.ErrorCode }{
            .{ "-1", .SchemaInvalid },    .{ "1.5", .SchemaInvalid },   .{ "1e-1", .SchemaInvalid },
            .{ "-1e30", .SchemaInvalid }, .{ "\"1\"", .SchemaInvalid }, .{ "null", .SchemaInvalid },
            .{ "0", null },               .{ "-0", null },              .{ "0.0", null },
            .{ "2.0", null },             .{ "10e-1", null },           .{ "1e2", null },
            .{ "1e30", null },
        }) |case| {
            const value, const want = case;
            errdefer std.debug.print("{s}: {s}\n", .{ keyword, value });
            const schema_json = try std.fmt.allocPrint(a, "{{\"{s}\":{s}}}", .{ keyword, value });
            defer a.free(schema_json);
            try std.testing.expectEqual(want, try compileCode(a, schema_json, .{}, null));
        }
    }

    for ([_][]const u8{
        "{\"minimum\":\"1\"}",                         "{\"maximum\":null}",
        "{\"exclusiveMinimum\":true}",                 "{\"exclusiveMaximum\":false}",
        "{\"multipleOf\":\"2\"}",                      "{\"multipleOf\":0}",
        "{\"multipleOf\":-2}",                         "{\"enum\":\"a\"}",
        "{\"uniqueItems\":\"true\"}",                  "{\"uniqueItems\":1}",
        "{\"pattern\":1}",                             "{\"format\":[]}",
        "{\"required\":\"a\"}",                        "{\"required\":true}",
        "{\"required\":[\"a\",1]}",                    "{\"properties\":[]}",
        "{\"patternProperties\":[]}",                  "{\"dependentRequired\":[]}",
        "{\"dependentRequired\":{\"a\":\"b\"}}",       "{\"dependentRequired\":{\"a\":[1]}}",
        "{\"dependentSchemas\":[]}",                   "{\"prefixItems\":{}}",
        "{\"allOf\":{}}",                              "{\"anyOf\":{}}",
        "{\"oneOf\":true}",                            "{\"$defs\":[]}",
        "{\"definitions\":1}",                         "{\"$id\":1}",
        "{\"$anchor\":1}",                             "{\"$dynamicAnchor\":{}}",
        "{\"properties\":{\"a\":{\"maxLength\":-1}}}",
    }) |schema_json| {
        errdefer std.debug.print("{s}\n", .{schema_json});
        try std.testing.expectEqual(@as(?json.ErrorCode, .SchemaInvalid), try compileCode(a, schema_json, .{}, null));
    }

    // What is no keyword stays without a meaning, also as the name of a property.
    for ([_][]const u8{
        "{\"title\":1,\"minimumLength\":-1}",
        "{\"properties\":{\"required\":{\"type\":\"string\"},\"maxLength\":true}}",
        "{\"const\":{\"maxLength\":-1},\"enum\":[{\"required\":1}],\"default\":{\"pattern\":2}}",
        "{\"dependentRequired\":{\"a\":[]},\"required\":[],\"multipleOf\":0.5}",
    }) |schema_json| {
        errdefer std.debug.print("{s}\n", .{schema_json});
        try std.testing.expectEqual(@as(?json.ErrorCode, null), try compileCode(a, schema_json, .{}, null));
    }
}

test "SONNY-8483: unevaluated keywords see what was evaluated in the same place" {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8, bool }{
        // The members of a value are not those of the object around it,
        .{ "{\"properties\":{\"p\":{\"properties\":{\"x\":{}}}},\"unevaluatedProperties\":false}", "{\"p\":{\"x\":1},\"x\":1}", false },
        .{ "{\"properties\":{\"p\":{\"properties\":{\"x\":{}}}},\"unevaluatedProperties\":false}", "{\"p\":{\"x\":1}}", true },
        .{ "{\"patternProperties\":{\"^p\":{\"additionalProperties\":true}},\"unevaluatedProperties\":false}", "{\"p\":{\"x\":1},\"x\":1}", false },
        .{ "{\"prefixItems\":[{\"items\":{}}],\"unevaluatedItems\":false}", "[[1,2],1]", false },
        .{ "{\"prefixItems\":[{\"items\":{}}],\"unevaluatedItems\":false}", "[[1,2]]", true },
        .{ "{\"contains\":{\"items\":{}},\"unevaluatedItems\":false}", "[[1,2],[3]]", true },
        // nor the other way round.
        .{ "{\"properties\":{\"x\":true,\"p\":{\"unevaluatedProperties\":false}}}", "{\"x\":1,\"p\":{\"x\":1}}", false },
        .{ "{\"items\":{\"unevaluatedItems\":false}}", "[[],[1]]", false },
        // A subschema does not see its neighbours or the schema around it,
        .{ "{\"allOf\":[{\"properties\":{\"x\":true}},{\"unevaluatedProperties\":false}]}", "{\"x\":1}", false },
        .{ "{\"properties\":{\"x\":true},\"allOf\":[{\"unevaluatedProperties\":false}]}", "{\"x\":1}", false },
        .{ "{\"properties\":{\"x\":true},\"$ref\":\"#/$defs/r\",\"$defs\":{\"r\":{\"unevaluatedProperties\":false}}}", "{\"x\":1}", false },
        .{ "{\"prefixItems\":[true],\"dependentSchemas\":{},\"allOf\":[{\"unevaluatedItems\":false}]}", "[1]", false },
        // which sees the subschema.
        .{ "{\"allOf\":[{\"properties\":{\"x\":true}}],\"unevaluatedProperties\":false}", "{\"x\":1}", true },
        .{ "{\"$ref\":\"#/$defs/r\",\"$defs\":{\"r\":{\"properties\":{\"x\":true}}},\"unevaluatedProperties\":false}", "{\"x\":1}", true },
        .{ "{\"dependentSchemas\":{\"x\":{\"properties\":{\"x\":true,\"y\":true}}},\"unevaluatedProperties\":false}", "{\"x\":1,\"y\":1}", true },
        .{ "{\"allOf\":[{\"unevaluatedProperties\":true}],\"unevaluatedProperties\":false}", "{\"x\":1}", true },
        .{ "{\"allOf\":[{\"unevaluatedItems\":true}],\"unevaluatedItems\":false}", "[1]", true },
        // Only schemas that match count.
        .{ "{\"anyOf\":[{\"properties\":{\"x\":true},\"required\":[\"y\"]},{\"properties\":{\"z\":true}}],\"unevaluatedProperties\":false}", "{\"x\":1}", false },
        .{ "{\"anyOf\":[{\"properties\":{\"x\":true}},{\"properties\":{\"z\":true}}],\"unevaluatedProperties\":false}", "{\"x\":1,\"z\":1}", true },
        .{ "{\"oneOf\":[{\"properties\":{\"x\":true},\"required\":[\"x\"]},{\"required\":[\"z\"]}],\"unevaluatedProperties\":false}", "{\"x\":1}", true },
        .{ "{\"oneOf\":[{\"properties\":{\"x\":true},\"required\":[\"y\"]},true],\"unevaluatedProperties\":false}", "{\"x\":1}", false },
        .{ "{\"if\":{\"properties\":{\"x\":true},\"required\":[\"y\"]},\"unevaluatedProperties\":false}", "{\"x\":1}", false },
        .{ "{\"if\":{\"properties\":{\"x\":true},\"required\":[\"y\"]},\"else\":{\"properties\":{\"x\":true}},\"unevaluatedProperties\":false}", "{\"x\":1}", true },
        .{ "{\"if\":{\"properties\":{\"x\":true}},\"then\":{\"properties\":{\"y\":true}},\"unevaluatedProperties\":false}", "{\"x\":1,\"y\":1}", true },
        .{ "{\"not\":{\"not\":{\"properties\":{\"x\":true}}},\"unevaluatedProperties\":false}", "{\"x\":1}", false },
        // A name is not a value.
        .{ "{\"propertyNames\":{\"properties\":{\"x\":true}},\"unevaluatedProperties\":false}", "{\"x\":1}", false },
        // Many members
        .{ "{\"allOf\":[{\"items\":true}],\"unevaluatedItems\":false}", "[" ++ "0," ** 200 ++ "0]", true },
        .{ "{\"allOf\":[{\"contains\":{\"const\":0}}],\"unevaluatedItems\":false}", "[" ++ "0," ** 200 ++ "1]", false },
    };
    for (cases) |case| {
        const schema_json, const text, const want = case;
        errdefer std.debug.print("schema: {s}\ninstance: {s}\n", .{ schema_json, text });
        var err = json.ParseError.init();
        var inst = try json.parse(a, text, .{}, &err);
        defer inst.deinit();
        try std.testing.expectEqual(want, try verdict(schema_json, inst.root, .{}));
    }
}

test "SONNY-8483: comparing numbers is accounted for by both lengths" {
    const a = std.testing.allocator;
    // A long number and 1,000 short ones, whichever side they are on
    const long = "1" ** 100_000;
    const short = "[" ++ "1," ** 1000 ++ "2]";
    const small: SchemaOptions = .{ .max_validation_steps = 100_000 };
    var err = json.ParseError.init();
    var number = try json.parse(a, long, .{}, &err);
    defer number.deinit();
    var numbers = try json.parse(a, short, .{}, &err);
    defer numbers.deinit();
    try std.testing.expectError(error.ValidationLimit, verdict("{\"enum\":" ++ short ++ "}", number.root, small));
    try std.testing.expectError(error.ValidationLimit, verdict("{\"items\":{\"const\":" ++ long ++ "}}", numbers.root, small));
}

test "SONNY-8483: a long bound is read once" {
    const a = std.testing.allocator;
    // 200,000 items: reading the million digits for each would take minutes.
    const items = try a.alloc(Value, 200_000);
    defer a.free(items);
    @memset(items, .{ .num = .{ .lexeme = "0", .digits = "0", .sign = 1, .exp10 = 0 } });
    const digits = "1" ** 1_000_000;
    for ([_]struct { []const u8, bool }{
        .{ "{\"items\":{\"minimum\":-" ++ digits ++ ",\"exclusiveMinimum\":-" ++ digits ++ "}}", true },
        .{ "{\"items\":{\"maximum\":" ++ digits ++ ",\"exclusiveMaximum\":" ++ digits ++ "}}", true },
        .{ "{\"items\":{\"minimum\":" ++ digits ++ "}}", false },
    }) |case| try std.testing.expectEqual(case[1], try verdict(case[0], .{ .arr = items }, .{}));
}

test "SONNY-8483: external schemas are fetched in the order of the references" {
    const a = std.testing.allocator;
    const Serve = struct {
        var next: usize = 0;
        fn resolve(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
            if (next != try std.fmt.parseInt(usize, uri["http://e/".len..], 10)) return error.WrongOrder;
            next += 1;
            return alloc.dupe(u8, "true");
        }
    };
    const resolver: Resolver = .{ .ctx = @ptrCast(@constCast(&{})), .resolve = Serve.resolve };
    var schema_json: std.Io.Writer.Allocating = .init(a);
    defer schema_json.deinit();
    const w = &schema_json.writer;
    for ([_][]const u8{ "{\"properties\":{", "},\"dependentSchemas\":{", "},\"$defs\":{", "},\"definitions\":{" }, 0..) |start, i| {
        try w.writeAll(start);
        for (0..30) |j| try w.print("{s}\"d{d}\":{{\"$ref\":\"http://e/{d}\"}}", .{ if (j > 0) "," else "", j * 7 % 30, i * 30 + j });
    }
    try w.writeAll("}}");
    try std.testing.expectEqual(null, try compileCode(a, schema_json.written(), .{}, resolver));
    try std.testing.expectEqual(120, Serve.next);
}

test "SONNY-8483: two schemas for one URI must be equal" {
    const a = std.testing.allocator;
    const Serve = struct {
        fn resolve(_: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
            const common = "{\"$id\":\"http://e/common\",\"$anchor\":\"n\",\"$dynamicAnchor\":\"n\",\"$defs\":{\"x\":{\"$id\":\"x\",\"type\":\"string\"}}}";
            const schemas = [_][2][]const u8{
                // Embeds another schema for http://b/
                .{ "http://a/", "{\"$defs\":{\"x\":{\"$id\":\"http://b/\"}}}" },
                .{ "http://b/", "{\"type\":\"string\"}" },
                // and one that nobody serves
                .{ "http://c/", "{\"$ref\":\"http://d/\",\"$defs\":{\"x\":{\"$id\":\"http://d/\",\"type\":\"string\"}}}" },
                .{ "http://broken/", "{" },
                .{ "http://embeds-broken/", "{\"$defs\":{\"x\":{\"$id\":\"http://broken/\"}}}" },
                // One document at two places
                .{ "http://x/s", "{\"$id\":\"http://x/s\",\"$anchor\":\"n\",\"type\":\"string\"}" },
                .{ "http://x/s.json", "{\"type\":\"string\",\"$anchor\":\"n\",\"$id\":\"http://x/s\"}" },
                .{ "http://x/other.json", "{\"$id\":\"http://x/s\",\"type\":\"null\"}" },
                // Two that embed the same one
                .{ "http://e/1", "{\"properties\":{\"p\":{\"$ref\":\"common\"}},\"$defs\":{\"c\":" ++ common ++ "}}" },
                .{ "http://e/2", "{\"$ref\":\"common#n\",\"$defs\":{\"c\":" ++ common ++ "}}" },
                .{ "http://e/3", "{\"$defs\":{\"c\":{\"$id\":\"http://e/common\"}}}" },
            };
            for (schemas) |schema| if (std.mem.eql(u8, uri, schema[0])) return alloc.dupe(u8, schema[1]);
            return error.NotFound;
        }
    };
    const resolver: Resolver = .{ .ctx = @ptrCast(@constCast(&{})), .resolve = Serve.resolve };
    for ([_]struct { [2][]const u8, ?json.ErrorCode }{
        .{ .{ "http://a/", "http://b/" }, .SchemaInvalid },
        .{ .{ "http://a/#/$defs/x", "http://b/" }, .SchemaInvalid },
        .{ .{ "http://c/", "http://d/" }, null },
        .{ .{ "http://embeds-broken/", "http://broken/" }, .RefUnresolved },
        .{ .{ "http://x/s", "http://x/s.json" }, null },
        .{ .{ "http://x/s.json", "http://x/s#n" }, null },
        .{ .{ "http://x/s", "http://x/other.json" }, .SchemaInvalid },
        .{ .{ "http://e/1", "http://e/2" }, null },
        .{ .{ "http://e/1", "http://e/3" }, .SchemaInvalid },
    }) |case| {
        const refs, const want = case;
        // In both orders, in an array and in objects
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
            inline for ([_][]const u8{
                "{{\"allOf\":[{{\"$ref\":\"{s}\"}},{{\"$ref\":\"{s}\"}}]}}",
                "{{\"$defs\":{{\"p\":{{\"$ref\":\"{s}\"}},\"q\":{{\"$ref\":\"{s}\"}}}}}}",
            }) |format| {
                const schema_json = try std.fmt.allocPrint(a, format, .{ refs[order[0]], refs[order[1]] });
                defer a.free(schema_json);
                errdefer std.debug.print("schema: {s}\n", .{schema_json});
                try std.testing.expectEqual(want, try compileCode(a, schema_json, .{}, resolver));
            }
        }
    }

    // The schema to compile answers for its own URIs, without a request.
    const bundle = "{\"$ref\":\"http://b/\",\"$defs\":{\"x\":{\"$id\":\"http://b/\",\"type\":\"null\"}}}";
    try std.testing.expectEqual(null, try compileCode(a, bundle, .{ .max_external_schemas = 0 }, resolver));

    // Comparing takes work as well.
    const long = "{\"$id\":\"http://e/a\",\"const\":\"" ++ "x" ** 40_000 ++ "\"}";
    const twice = "{\"$defs\":{\"a\":" ++ long ++ ",\"b\":" ++ long ++ "}}";
    try std.testing.expectEqual(null, try compileCode(a, twice, .{}, null));
    try std.testing.expectEqual(.SchemaLimit, try compileCode(a, twice, .{ .max_schema_work = 2_000 }, null));
}

test "SONNY-8483: only a schema that does not exist can be replaced" {
    const a = std.testing.allocator;
    const Serve = struct {
        fail: anyerror,

        fn resolve(ctx: *anyopaque, uri: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const schemas = [_][2][]const u8{
                .{ "http://a/", "{\"$defs\":{\"x\":{\"$id\":\"http://b/\",\"$anchor\":\"n\"}}}" },
                // Leads to http://a/, directly and over another schema
                .{ "http://c/", "{\"allOf\":[{\"$ref\":\"http://a/\"},{\"$ref\":\"http://b/#n\"}]}" },
                .{ "http://d/", "{\"allOf\":[{\"$ref\":\"http://b/\"},{\"$ref\":\"http://c/\"}]}" },
                // Does not
                .{ "http://e/", "{\"$ref\":\"http://b/\"}" },
                .{ "http://e/n", "{\"$ref\":\"http://b/#n\"}" },
                .{ "http://loop/", "{\"$ref\":\"http://loop/2\"}" },
                .{ "http://loop/2", "{\"allOf\":[{\"$ref\":\"http://loop/\"},{\"$ref\":\"http://b/\"}]}" },
            };
            for (schemas) |schema| if (std.mem.eql(u8, uri, schema[0])) return alloc.dupe(u8, schema[1]);
            return self.fail;
        }
    };
    var serve: Serve = .{ .fail = error.NotFound };
    const resolver: Resolver = .{ .ctx = &serve, .resolve = Serve.resolve };
    for ([_]struct { []const u8, ?json.ErrorCode }{
        .{ "{\"allOf\":[{\"$ref\":\"http://a/\"},{\"$ref\":\"http://b/\"}]}", null },
        .{ "{\"allOf\":[{\"$ref\":\"http://b/\"},{\"$ref\":\"http://a/\"}]}", null },
        .{ "{\"$ref\":\"http://c/\"}", null },
        .{ "{\"$ref\":\"http://d/\"}", null },
        .{ "{\"allOf\":[{\"$ref\":\"http://e/\"},{\"$ref\":\"http://a/\"}]}", .RefUnresolved },
        .{ "{\"allOf\":[{\"$ref\":\"http://a/\"},{\"$ref\":\"http://e/n\"}]}", .RefUnresolved },
        .{ "{\"allOf\":[{\"$ref\":\"http://a/\"},{\"$ref\":\"http://loop/\"}]}", .RefUnresolved },
        .{ "{\"$ref\":\"http://nowhere/\"}", .RefUnresolved },
    }) |case| {
        const schema_json, const want = case;
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        serve.fail = error.NotFound;
        try std.testing.expectEqual(want, try compileCode(a, schema_json, .{}, resolver));
        serve.fail = error.Timeout;
        try std.testing.expectEqual(.ResolverFailed, try compileCode(a, schema_json, .{}, resolver));
    }
}

test "SONNY-8483: formats are checked, and unknown ones are refused" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "date-time", "T", false },               .{ "date-time", "2024-01-01T00:00:00Z", true },
        .{ "email", "@", false },                   .{ "email", "a@b.c", true },
        .{ "date", "abcd-ef-gh", false },           .{ "date", "2024-01-01", true },
        .{ "time", "x", false },                    .{ "time", "00:00:00Z", true },
        .{ "hostname", "-", false },                .{ "hostname", "a.b", true },
        .{ "ipv4", "anything", false },             .{ "ipv4", "10.0.0.1", true },
        .{ "ipv6", "anything", false },             .{ "ipv6", "::1", true },
        .{ "uri", "://", false },                   .{ "uri", "urn:isbn:1", true },
        .{ "uri", "a", false },                     .{ "uri-reference", "a", true },
        .{ "uri-reference", ":", false },           .{ "uuid", "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz", false },
        .{ "regex", "(", false },                   .{ "regex", "^a+$", true },
        .{ "regex", "a{1000}{1000}{1000}", false },
    }) |case| {
        const format, const text, const want = case;
        errdefer std.debug.print("{s}: {s}\n", .{ format, text });
        const schema_json = try std.fmt.allocPrint(a, "{{\"format\":\"{s}\"}}", .{format});
        defer a.free(schema_json);
        if (verdict(schema_json, .{ .str = text }, .{})) |got| {
            try std.testing.expectEqual(want, got);
        } else |err| {
            // Too large a pattern is no verdict.
            try std.testing.expectEqual(error.ValidationLimit, err);
            try std.testing.expect(!want);
        }
        // Only strings have a format, and an annotation has no effect.
        try std.testing.expect(try verdict(schema_json, .null, .{}));
        try std.testing.expect(try verdict(schema_json, .{ .str = text }, .{ .format_assertion = false }));
    }

    const unknown = "{\"properties\":{\"a\":{\"format\":\"ipv5\"}}}";
    try std.testing.expectEqual(.UnknownFormat, try compileCode(a, unknown, .{}, null));
    try std.testing.expectEqual(null, try compileCode(a, unknown, .{ .format_assertion = false }, null));
    try std.testing.expectEqual(null, try compileCode(a, unknown, .{ .ignore_unknown_formats = true }, null));
    const custom = [_]json.FormatValidator{.{ .name = "ipv5", .validate = struct {
        fn validate(text: []const u8) bool {
            return text.len == 5;
        }
    }.validate }};
    try std.testing.expectEqual(null, try compileCode(a, unknown, .{ .custom_formats = &custom }, null));

    // The options for `validate` can be others than those for `compile`.
    var err = json.ParseError.init();
    var doc = try json.parse(a, "{\"format\":\"ipv5\"}", .{}, &err);
    defer doc.deinit();
    var compiled = try compile(a, &doc, .{ .format_assertion = false }, null, &err);
    defer compiled.deinit();
    try std.testing.expectError(error.UnknownFormat, validate(a, &compiled, .{ .str = "a" }, .{}));
    var report = try validate(a, &compiled, .{ .str = "a" }, .{ .custom_formats = &custom });
    defer report.deinit(a);
    try std.testing.expect(!report.ok);
}

test "SONNY-8483: a compiled schema does not need its document" {
    const a = std.testing.allocator;
    const number = "1" ** 100;
    for ([_][]const u8{
        "{\"const\":" ++ number ++ "}",                                                    "{\"enum\":[null," ++ number ++ "]}",
        "{\"minimum\":" ++ number ++ "}",                                                  "{\"maximum\":" ++ number ++ "}",
        "{\"exclusiveMinimum\":1,\"minimum\":" ++ number ++ "}",                           "{\"const\":" ++ number ++ ",\"multipleOf\":1111111111}",
        "{\"exclusiveMaximum\":" ++ number ++ "1}",                                        "{\"exclusiveMinimum\":-" ++ number ++ ",\"required\":[\"a\"]}",
        "{\"const\":" ++ number ++ ",\"$defs\":{\"a\":{\"const\":{\"a\":[\"b\",true]}}}}",
    }) |schema_json| {
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        var err = json.ParseError.init();
        var compiled = blk: {
            const text = try a.dupe(u8, schema_json);
            defer a.free(text);
            // Freed memory is overwritten.
            defer @memset(text, 'x');
            var buffer: [16 * 1024]u8 = undefined;
            defer @memset(&buffer, 'x');
            var fba = std.heap.FixedBufferAllocator.init(&buffer);
            const doc = try json.parse(fba.allocator(), text, .{}, &err);
            break :blk try compile(a, &doc, .{}, null, &err);
        };
        defer compiled.deinit();
        var inst = try json.parse(a, number, .{}, &err);
        defer inst.deinit();
        const report = try validate(a, &compiled, inst.root, .{});
        defer {
            for (report.errors) |e| freeError(a, e);
            a.free(report.errors);
        }
        try std.testing.expect(report.ok);
    }
}

test "SONNY-8483: exponents beyond the limit give no verdict" {
    const a = std.testing.allocator;
    var err = json.ParseError.init();
    for ([_]struct { []const u8, []const u8, ?bool }{
        .{ "{\"maximum\":1e1000000000}", "1e2000000000", false },
        .{ "{\"const\":1e1000000000}", "1e2000000000", false },
        .{ "{\"exclusiveMinimum\":1e-2000000000}", "1e-1000000000", true },
        .{ "{\"maximum\":10}", "1e99999999999", null },
        .{ "{\"exclusiveMinimum\":0}", "1e-99999999999", null },
        .{ "{\"multipleOf\":3}", "1e99999999999", null },
        .{ "{\"const\":1e99999999998}", "1e99999999999", null },
        .{ "{\"enum\":[1e-99999999998]}", "1e-99999999999", null },
        .{ "{\"uniqueItems\":true}", "[1e99999999998,1e99999999999]", null },
        .{ "{\"not\":{\"const\":1e99999999998}}", "1e99999999999", null },
        // Clear all the same
        .{ "{\"const\":2e99999999999}", "1e99999999999", false },
        .{ "{\"const\":-1e99999999999}", "1e99999999999", false },
        .{ "{\"const\":1e-99999999999}", "1e99999999999", false },
        .{ "{\"const\":1e1000000000}", "1e99999999999", false },
        .{ "{\"type\":\"integer\"}", "1e99999999999", true },
        .{ "{\"type\":\"integer\"}", "1e-99999999999", false },
        .{ "{\"maximum\":0}", "0e99999999999", true },
        .{ "{\"maxLength\":1e99999999999}", "\"a\"", true },
    }) |case| {
        const schema_json, const text, const want = case;
        errdefer std.debug.print("schema: {s}\ninstance: {s}\n", .{ schema_json, text });
        var inst = try json.parse(a, text, .{}, &err);
        defer inst.deinit();
        const got: ?bool = verdict(schema_json, inst.root, .{}) catch |e| switch (e) {
            error.ValidationLimit => null,
            else => return e,
        };
        try std.testing.expectEqual(want, got);
    }
    for ([_][]const u8{ "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf" }) |keyword| {
        for ([_][]const u8{ "1e99999999999", "1e-99999999999" }) |bound| {
            const schema_json = try std.fmt.allocPrint(a, "{{\"{s}\":{s}}}", .{ keyword, bound });
            defer a.free(schema_json);
            try std.testing.expectEqual(.SchemaLimit, try compileCode(a, schema_json, .{}, null));
        }
    }
}

test "SONNY-8483: keywords of other drafts are refused" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, ?json.ErrorCode }{
        .{ "{\"dependencies\":{\"card\":[\"cvv\"]}}", .SchemaInvalid },
        .{ "{\"items\":{\"dependencies\":{}}}", .SchemaInvalid },
        .{ "{\"$schema\":\"http://json-schema.org/draft-07/schema#\"}", .SchemaInvalid },
        .{ "{\"$schema\":\"https://json-schema.org/draft/2019-09/schema\"}", .SchemaInvalid },
        .{ "{\"$defs\":{\"a\":{\"$id\":\"http://a/\",\"$schema\":\"http://json-schema.org/draft-04/schema\"}}}", .SchemaInvalid },
        .{ "{\"$schema\":1}", .SchemaInvalid },
        .{ "{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\"}", null },
        .{ "{\"$schema\":\"http://json-schema.org/draft/2020-12/schema#\"}", null },
        .{ "{\"$schema\":\"http://e/my-schema\"}", null },
        // Names, not keywords
        .{ "{\"properties\":{\"dependencies\":{},\"$schema\":{}},\"const\":{\"dependencies\":1}}", null },
    }) |case| {
        const schema_json, const want = case;
        errdefer std.debug.print("schema: {s}\n", .{schema_json});
        try std.testing.expectEqual(want, try compileCode(a, schema_json, .{}, null));
    }
}

test "SONNY-8483: multipleOf accounts for the size of exponents" {
    const a = std.testing.allocator;
    const items = try a.alloc(Value, 1000);
    defer a.free(items);
    const schema_json = "{\"items\":{\"multipleOf\":7}}";
    for ([_]struct { i32, ?anyerror }{ .{ 0, null }, .{ 2_000_000_000, error.ValidationLimit } }) |case| {
        const exp10, const want = case;
        @memset(items, .{ .num = .{ .lexeme = "", .digits = "7", .sign = 1, .exp10 = exp10 } });
        if (verdict(schema_json, .{ .arr = items }, .{ .max_validation_steps = 20_000 })) |ok| {
            try std.testing.expect(ok and want == null);
        } else |err| try std.testing.expectEqual(want, @as(?anyerror, err));
    }
}
