// The C API (see include/facetdb.h). A thin layer over Database: it converts
// C structs to Zig ones and back, and errors to codes.
const std = @import("std");
const fdb = @import("facetdb");

const Query = fdb.Query;
const Database = fdb.Database;

const allocator = std.heap.c_allocator;

// The database only uses its Io for mutexes, which work across threads with
// any Threaded instance. This one installs no signal handlers, so it doesn't
// interfere with the host's runtime (e.g. Go's).
var threaded: std.Io.Threaded = .init_single_threaded;

const String = fdb.String;

const Config = extern struct {
    db_path: [*:0]const u8,
    hierarchy_sep: u8,
    sort_fields: [*]const String,
    sort_fields_len: u32,
    isolated: ?[*]const String, // NULL when isolated_len is 0
    isolated_len: u32,
    text_fields: ?[*]const String,
    text_fields_len: u32,
    text_categories: ?[*]const String,
    text_categories_len: u32,
    text_attributes: ?[*]const String,
    text_attributes_len: u32,
    id_mode: u8, // fdb.IdMode
    sync: u8, // Sqlite.Sync
    payload_mode: u8, // fdb.PayloadMode
};

const Clause = extern struct {
    name: String,
    values: [*]const String,
    values_len: u32,
};

const FacetRequest = extern struct {
    name: String,
    parent: String,
    limit: u32,
    min_count: u32,
    order: u8, // 0 = name, 1 = count
    disjunctive: u8,
};

const QueryC = extern struct {
    limit: u32,
    offset: u32,
    sort_field: String, // len == 0 for no sort
    sort_desc: u8,
    clauses: [*]const Clause,
    clauses_len: u32,
    facets: [*]const FacetRequest,
    facets_len: u32,
    text: String,
    results: u8, // Query.Results
    format: u8, // Query.Format
};

const Value = extern struct {
    value: String,
    count: u32,
    has_children: u8,
};

const Panel = extern struct {
    name: String,
    parent: String,
    values: [*]const Value,
    values_len: u32,
};

const Result = extern struct {
    total: u32,
    generation: u64,
    docs: [*]const u32,
    docs_len: u32,
    keys: [*]const String,
    keys_len: u32,
    panels: [*]const Panel,
    panels_len: u32,
    partial: u8,
    text_ignored: u8,
    payloads: [*]const String,
    payloads_len: u32,
    json: String,
    handle: ?*Query.Result,
};

const Child = extern struct {
    name: String,
    value: String,
    count: u64,
};

const Children = extern struct {
    children: [*]const Child,
    len: u32,
    handle: ?*ChildrenHandle,
};

const ChildrenHandle = struct {
    it: Database.ChildIterator,
    arena: std.heap.ArenaAllocator,
};

fn code(err: anyerror) c_int {
    return @intFromError(err);
}

fn slice(s: String) []const u8 {
    if (s.len == 0) return "";
    return s.ptr[0..s.len];
}

fn string(s: []const u8) String {
    return .{ .len = @intCast(s.len), .ptr = s.ptr };
}

export fn facetdb_error_name(err: c_int) [*:0]const u8 {
    if (err == 0) return "OK";
    return @errorName(@errorFromInt(@as(@Int(.unsigned, @bitSizeOf(anyerror)), @intCast(err))));
}

export fn facetdb_open(config: *const Config, out: **Database) c_int {
    const db = open(config) catch |err| return code(err);
    out.* = db;
    return 0;
}

fn open(config: *const Config) !*Database {
    // Database.init dupes the sort field names and isolated patterns.
    const sort_fields = try allocator.alloc([]const u8, config.sort_fields_len);
    defer allocator.free(sort_fields);
    for (sort_fields, config.sort_fields[0..config.sort_fields_len]) |*field, s| {
        field.* = slice(s);
    }
    const isolated = try allocator.alloc([]const u8, config.isolated_len);
    defer allocator.free(isolated);
    if (config.isolated) |patterns| {
        for (isolated, patterns[0..config.isolated_len]) |*pattern, s| {
            pattern.* = slice(s);
        }
    } else if (config.isolated_len != 0) {
        return error.InvalidArgument;
    }
    const text_fields = try strings(config.text_fields, config.text_fields_len);
    defer allocator.free(text_fields);
    const text_categories = try strings(config.text_categories, config.text_categories_len);
    defer allocator.free(text_categories);
    const text_attributes = try strings(config.text_attributes, config.text_attributes_len);
    defer allocator.free(text_attributes);
    return Database.init(threaded.io(), allocator, .{
        .db_path = std.mem.span(config.db_path),
        .hierarchy_sep = config.hierarchy_sep,
        .sort_fields = sort_fields,
        .isolated = isolated,
        .text_fields = text_fields,
        .text_categories = text_categories,
        .text_attributes = text_attributes,
        .id_mode = std.enums.fromInt(fdb.IdMode, config.id_mode) orelse return error.InvalidIdMode,
        .sync = std.enums.fromInt(fdb.Sync, config.sync) orelse return error.InvalidSync,
        .payload_mode = std.enums.fromInt(fdb.PayloadMode, config.payload_mode) orelse return error.InvalidPayloadMode,
    });
}

// The slices of a C array of strings (which is NULL when len is 0). The caller
// frees the result.
fn strings(ptr: ?[*]const String, len: u32) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, len);
    if (len == 0) return out;
    const list = ptr orelse {
        allocator.free(out);
        return error.InvalidArgument;
    };
    for (out, list[0..len]) |*o, s| {
        o.* = slice(s);
    }
    return out;
}

export fn facetdb_close(db: *Database) void {
    db.deinit();
}

// NULL is no payload (insert) or keeps it (patch)
fn toPayload(payload: ?*const String) ?[]const u8 {
    const p = payload orelse return null;
    return slice(p.*);
}

// C callers pass NULL with a len of 0
fn toFacets(ptr: ?[*]const fdb.Facet, len: u32) fdb.Facets {
    if (len == 0) return .{ .len = 0, .ptr = &.{} };
    return .{ .len = len, .ptr = ptr.? };
}

export fn facetdb_insert(db: *Database, id: u32, list: ?[*]const fdb.Facet, len: u32, payload: ?*const String) c_int {
    db.insertDocument(id, toFacets(list, len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_patch(
    db: *Database,
    id: u32,
    add: ?[*]const fdb.Facet,
    add_len: u32,
    remove: ?[*]const fdb.Facet,
    remove_len: u32,
    payload: ?*const String,
) c_int {
    db.patchDocument(id, toFacets(add, add_len), toFacets(remove, remove_len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_delete(db: *Database, id: u32) c_int {
    db.deleteDocument(id) catch |err| return code(err);
    return 0;
}

export fn facetdb_insert_key(db: *Database, key: String, list: ?[*]const fdb.Facet, len: u32, payload: ?*const String) c_int {
    db.insertKeyed(slice(key), toFacets(list, len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_patch_key(
    db: *Database,
    key: String,
    add: ?[*]const fdb.Facet,
    add_len: u32,
    remove: ?[*]const fdb.Facet,
    remove_len: u32,
    payload: ?*const String,
) c_int {
    db.patchKeyed(slice(key), toFacets(add, add_len), toFacets(remove, remove_len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_delete_key(db: *Database, key: String) c_int {
    db.deleteKeyed(slice(key)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_new(db: *Database, out: **Database.Changes) c_int {
    const changes = allocator.create(Database.Changes) catch |err| return code(err);
    changes.* = db.changes();
    out.* = changes;
    return 0;
}

export fn facetdb_changes_free(changes: *Database.Changes) void {
    changes.deinit();
    allocator.destroy(changes);
}

export fn facetdb_changes_insert(changes: *Database.Changes, id: u32, list: ?[*]const fdb.Facet, len: u32, payload: ?*const String) c_int {
    changes.insert(id, toFacets(list, len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_insert_key(changes: *Database.Changes, key: String, list: ?[*]const fdb.Facet, len: u32, payload: ?*const String) c_int {
    changes.insertKeyed(slice(key), toFacets(list, len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_patch(
    changes: *Database.Changes,
    id: u32,
    add: ?[*]const fdb.Facet,
    add_len: u32,
    remove: ?[*]const fdb.Facet,
    remove_len: u32,
    payload: ?*const String,
) c_int {
    changes.patch(id, toFacets(add, add_len), toFacets(remove, remove_len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_patch_key(
    changes: *Database.Changes,
    key: String,
    add: ?[*]const fdb.Facet,
    add_len: u32,
    remove: ?[*]const fdb.Facet,
    remove_len: u32,
    payload: ?*const String,
) c_int {
    changes.patchKeyed(slice(key), toFacets(add, add_len), toFacets(remove, remove_len), toPayload(payload)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_delete(changes: *Database.Changes, id: u32) c_int {
    changes.delete(id) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_delete_key(changes: *Database.Changes, key: String) c_int {
    changes.deleteKeyed(slice(key)) catch |err| return code(err);
    return 0;
}

export fn facetdb_changes_commit(changes: *Database.Changes) c_int {
    changes.commit() catch |err| return code(err);
    return 0;
}

export fn facetdb_update(db: *Database) c_int {
    db.update() catch |err| return code(err);
    return 0;
}

export fn facetdb_query_run(db: *Database, qc: *const QueryC, out: *Result) c_int {
    out.* = query(db, qc) catch |err| return code(err);
    return 0;
}

fn query(db: *Database, qc: *const QueryC) !Result {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const clauses = try sa.alloc(Query.Clause, qc.clauses_len);
    for (clauses, qc.clauses[0..qc.clauses_len]) |*clause, c| {
        const values = try sa.alloc([]const u8, c.values_len);
        for (values, c.values[0..c.values_len]) |*v, s| {
            v.* = slice(s);
        }
        clause.* = .{ .name = slice(c.name), .values = values };
    }

    const facets = try sa.alloc(Query.Facet, qc.facets_len);
    for (facets, qc.facets[0..qc.facets_len]) |*facet, f| {
        facet.* = .{
            .name = slice(f.name),
            .parent = slice(f.parent),
            .limit = f.limit,
            .min_count = f.min_count,
            .order = if (f.order == 1) .count else .name,
            .disjunctive = f.disjunctive != 0,
        };
    }

    const handle = try allocator.create(Query.Result);
    errdefer allocator.destroy(handle);

    handle.* = try db.query(allocator, .{
        .limit = qc.limit,
        .offset = qc.offset,
        .sort = if (qc.sort_field.len == 0) null else .{ .field = slice(qc.sort_field), .desc = qc.sort_desc != 0 },
        .clauses = clauses,
        .facets = facets,
        .text = slice(qc.text),
        .results = std.enums.fromInt(Query.Results, qc.results) orelse return error.InvalidResults,
        .format = std.enums.fromInt(Query.Format, qc.format) orelse return error.InvalidFormat,
    });
    errdefer handle.deinit();

    // Panel names point into the caller's query, which may not outlive this
    // call. Values point into the snapshot, which the result holds.
    const arena = handle.arena.allocator();
    const panels = try arena.alloc(Panel, handle.facets.len);
    for (panels, handle.facets) |*panel, p| {
        const values = try arena.alloc(Value, p.values.len);
        for (values, p.values) |*v, pv| {
            v.* = .{ .value = string(pv.value), .count = pv.count, .has_children = @intFromBool(pv.has_children) };
        }
        panel.* = .{
            .name = string(try arena.dupe(u8, p.name)),
            .parent = string(try arena.dupe(u8, p.parent)),
            .values = values.ptr,
            .values_len = @intCast(values.len),
        };
    }

    // In mapped id mode, docs are internal ids: only the keys mean anything
    // to the caller.
    const mapped = db.idMode() == .mapped;
    const keys = try arena.alloc(String, handle.keys.len);
    for (keys, handle.keys) |*k, key| {
        k.* = string(key);
    }

    // A missing payload is an empty one: an empty payload can't be stored.
    const payloads = try arena.alloc(String, handle.payloads.len);
    for (payloads, handle.payloads) |*p, payload| {
        p.* = string(payload orelse "");
    }

    return .{
        .total = handle.total,
        .generation = handle.generation,
        .docs = handle.docs.ptr,
        .docs_len = if (mapped) 0 else @intCast(handle.docs.len),
        .keys = keys.ptr,
        .keys_len = @intCast(keys.len),
        .panels = panels.ptr,
        .panels_len = @intCast(panels.len),
        .partial = @intFromBool(handle.partial),
        .text_ignored = @intFromBool(handle.text_ignored),
        .payloads = payloads.ptr,
        .payloads_len = @intCast(payloads.len),
        .json = string(handle.json),
        .handle = handle,
    };
}

export fn facetdb_result_free(result: *Result) void {
    const handle = result.handle orelse return;
    handle.deinit();
    allocator.destroy(handle);
    result.handle = null;
}

export fn facetdb_children(db: *Database, name: String, value: String, out: *Children) c_int {
    out.* = children(db, slice(name), slice(value)) catch |err| return code(err);
    return 0;
}

fn children(db: *Database, name: []const u8, value: []const u8) !Children {
    const handle = try allocator.create(ChildrenHandle);
    errdefer allocator.destroy(handle);

    handle.* = .{ .it = try db.children(name, value), .arena = .init(allocator) };
    errdefer {
        handle.arena.deinit();
        handle.it.deinit();
    }

    const list = try handle.arena.allocator().alloc(Child, handle.it.ids.len);
    var i: usize = 0;
    while (handle.it.next()) |child| : (i += 1) {
        list[i] = .{ .name = string(child.name), .value = string(child.value), .count = child.count };
    }
    return .{ .children = list.ptr, .len = @intCast(list.len), .handle = handle };
}

export fn facetdb_children_free(c: *Children) void {
    const handle = c.handle orelse return;
    handle.arena.deinit();
    handle.it.deinit();
    allocator.destroy(handle);
    c.handle = null;
}
