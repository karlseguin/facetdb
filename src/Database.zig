const std = @import("std");
const fdb = @import("facetdb");

const json = @import("json.zig");
const text = @import("text.zig");
const Query = @import("Query.zig");
const Sorted = @import("Sorted.zig");
const Builder = @import("Builder.zig");
const Storage = @import("Storage.zig");
const Snapshot = @import("Snapshot.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Database = @This();

io: Io,
builder: Builder,
storage: Storage,
allocator: Allocator,
schema: Snapshot.Schema,
payload_mode: fdb.PayloadMode,
arena: std.heap.ArenaAllocator,
// The current snapshot used by queries, builder replaces it
current: Snapshot.Current,

pub fn init(io: Io, allocator: Allocator, config: fdb.Config) !*Database {
    const storage = try Storage.init(io, allocator, config.db_path, .{
        .id_mode = config.id_mode,
        .sync = config.sync,
        .payload_cache_size = config.payload_cache_size,
    });
    errdefer storage.deinit();

    const self = try allocator.create(Database);
    errdefer allocator.destroy(self);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    const aa = arena.allocator();

    const sort_fields = try dupeAll(aa, config.sort_fields);
    if (config.text_fields.len != 0 and text.validSeparator(config.hierarchy_sep) == false) {
        return error.InvalidHierarchySep;
    }
    if (config.text_fields.len > text.max_fields) {
        return error.TooManyTextFields;
    }
    try validateText(config);

    const isolated = try aa.alloc([]const u8, config.isolated.len);
    for (isolated, config.isolated) |*pattern, source| {
        if (Snapshot.Schema.validPattern(source) == false) {
            return error.InvalidIsolatedPattern;
        }
        pattern.* = try aa.dupe(u8, source);
    }
    const text_fields = try dupeAll(aa, config.text_fields);
    const text_categories = try dupeAll(aa, config.text_categories);
    const text_attributes = try dupeAll(aa, config.text_attributes);

    // Copies the arena's state: nothing may allocate from aa after this.
    self.* = .{
        .io = io,
        .arena = arena,
        .storage = storage,
        .allocator = allocator,
        .builder = undefined,
        .current = undefined,
        .payload_mode = config.payload_mode,
        .schema = .{
            .isolated = isolated,
            .sort_fields = sort_fields,
            .text_fields = text_fields,
            .text_categories = text_categories,
            .text_attributes = text_attributes,
            .hierarchy_sep = config.hierarchy_sep,
        },
    };

    self.builder = .init(self);
    errdefer self.builder.deinit();

    self.current = .init(try Snapshot.initEmpty(&self.builder.state.pool, &self.schema));
    errdefer self.current.get().destroy();

    try self.builder.load();
    return self;
}

// A facet is one thing: a set, a sort field, text, or labels (which are sets).
fn validateText(config: fdb.Config) !void {
    const contains = struct {
        fn f(list: []const []const u8, name: []const u8) usize {
            var n: usize = 0;
            for (list) |s| n += @intFromBool(std.mem.eql(u8, s, name));
            return n;
        }
    }.f;
    for (config.text_fields) |name| {
        if (name.len == 0 or contains(config.text_fields, name) != 1 or contains(config.sort_fields, name) != 0) {
            return error.InvalidTextFields;
        }
        if (contains(config.text_categories, name) != 0 or contains(config.text_attributes, name) != 0) {
            return error.InvalidTextFields;
        }
    }
    for ([_][]const []const u8{ config.text_categories, config.text_attributes }) |names| {
        for (names) |name| {
            if (name.len == 0 or contains(config.sort_fields, name) != 0) {
                return error.InvalidTextFields;
            }
            // a category or an attribute, once: its words are labels once
            if (contains(config.text_categories, name) + contains(config.text_attributes, name) != 1) {
                return error.InvalidTextFields;
            }
        }
        // labels are only searched with text fields (Query.text needs them)
        if (names.len != 0 and config.text_fields.len == 0) {
            return error.InvalidTextFields;
        }
    }
}

fn dupeAll(allocator: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, list.len);
    for (out, list) |*o, s| {
        o.* = try allocator.dupe(u8, s);
    }
    return out;
}

// assumes no more threads are using the database, and that every Result
// and iterator was deinit'd
pub fn deinit(self: *Database) void {
    self.current.get().destroy();
    self.builder.deinit();
    self.storage.deinit();
    self.arena.deinit();

    const allocator = self.allocator;
    allocator.destroy(self);
}

pub fn idMode(self: *const Database) fdb.IdMode {
    return self.storage.id_mode;
}

// The caller must deinit the result. In mapped id mode, result.keys are the
// documents' keys (result.docs are internal ids, which are reused).
//
// Payloads are read from storage after the query, without blocking updates.
// One that an update changed or deleted after this generation can be newer
// than it, or missing (null).
pub fn query(self: *Database, allocator: Allocator, q: Query) !Query.Result {
    if (q.format == .json and q.results == .payloads and self.payload_mode.isJson() == false) {
        return error.PayloadsNotJson;
    }
    const snapshot = self.current.acquire();
    var result = q.run(allocator, snapshot, &self.schema) catch |err| {
        snapshot.release();
        return err;
    };
    errdefer result.deinit();

    if (self.idMode() == .mapped) {
        const keys = try result.arena.allocator().alloc([]const u8, result.docs.len);
        for (keys, result.docs) |*key, doc| {
            key.* = snapshot.docKey(doc).?;
        }
        result.keys = keys;
    }

    if (q.results == .payloads) {
        const arena = result.arena.allocator();
        const payloads = try arena.alloc(?[]const u8, result.docs.len);
        switch (self.idMode()) {
            .mapped => try self.storage.getPayloads(arena, result.keys, payloads),
            .raw => {
                const bufs = try arena.alloc([4]u8, result.docs.len);
                const keys = try arena.alloc([]const u8, result.docs.len);
                for (bufs, keys, result.docs) |*buf, *key, doc| {
                    buf.* = Storage.payloadKey(doc);
                    key.* = buf;
                }
                try self.storage.getPayloads(arena, keys, payloads);
            },
        }
        result.payloads = payloads;
    }

    if (q.format == .json) {
        result.json = try json.write(result.arena.allocator(), &result, q.results, self.idMode());
    }
    return result;
}

// The direct children of a node, sorted by name. value "" is the facet's top
// level.
pub fn children(self: *Database, name: []const u8, value: []const u8) !ChildIterator {
    if (name.len == 0 and self.schema.reservesEmptyName()) {
        // The empty name is the text index's facet, whose values are trigrams.
        return error.InvalidFacetName;
    }
    const snapshot = self.current.acquire();
    errdefer snapshot.release();

    const parent = blk: {
        if (value.len == 0) {
            break :blk snapshot.find(name);
        }
        const key = try std.mem.concat(self.allocator, u8, &.{ name, "\x00", value });
        defer self.allocator.free(key);
        break :blk snapshot.find(key);
    };

    return .{
        .snapshot = snapshot,
        .ids = if (parent) |id| snapshot.children(id) else &.{},
    };
}

// Queues the document, replacing what it had (its payload too: a null or
// empty one means it has none). It isn't visible until update. A document
// without facets is deleted.
// The indexes are arrays over the document ids
pub fn insertDocument(self: *Database, id: u32, facets: fdb.Facets, payload: ?[]const u8) !void {
    try self.expectMode(.raw);
    try self.insert(&.fromId(id), facets, payload);
}

// insertDocument, for the mapped id mode
pub fn insertKeyed(self: *Database, key: []const u8, facets: fdb.Facets, payload: ?[]const u8) !void {
    try self.expectMode(.mapped);
    try self.insert(&try .fromKey(key), facets, payload);
}

fn insert(self: *Database, doc: *const Storage.DocRef, facets: fdb.Facets, payload: ?[]const u8) !void {
    try self.validate(facets, true);
    try self.validatePayload(payload);
    try self.storage.queueUpsert(self.allocator, doc, facets, payload);
}

// Queues changes to the document's facets. It isn't visible until update.
// Removes are applied first and an empty value removes every value of that
// facet. Sort fields and text fields have one value, so adding one replaces the
// old one (if there is any). If the document doesn't exist, it's created. If it
// has no more facets, it's deleted, payload included. A null payload keeps
// the document's, an empty one removes it.
pub fn patchDocument(self: *Database, id: u32, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
    try self.expectMode(.raw);
    try self.patch(&.fromId(id), add, remove, payload);
}

// patchDocument, for the mapped id mode
pub fn patchKeyed(self: *Database, key: []const u8, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
    try self.expectMode(.mapped);
    try self.patch(&try .fromKey(key), add, remove, payload);
}

fn patch(self: *Database, doc: *const Storage.DocRef, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
    try self.validate(add, true);
    try self.validate(remove, false);
    try self.validatePayload(payload);
    try self.storage.queuePatch(self.allocator, doc, add, remove, payload);
}

fn validatePayload(self: *const Database, payload: ?[]const u8) !void {
    const p = payload orelse return;
    if (p.len > fdb.max_payload_len) {
        return error.PayloadTooLong;
    }
    // empty is no payload, not a JSON value
    if (self.payload_mode == .json_checked and p.len != 0) {
        if (try std.json.validate(self.allocator, p) == false) {
            return error.InvalidJson;
        }
    }
}

fn expectMode(self: *const Database, mode: fdb.IdMode) !void {
    if (self.idMode() != mode) {
        return error.WrongIdMode;
    }
}

// adding: facets that are inserted or added, not removed
fn validate(self: *const Database, facets: fdb.Facets, adding: bool) !void {
    for (facets.ptr[0..facets.len]) |facet| {
        if (@as(usize, facet.name.len) + 1 + facet.value.len > std.math.maxInt(u16)) {
            return error.FacetTooLong;
        }
        if (adding == false) {
            // Removing is always fine: even an empty name, from before it
            // was reserved.
            continue;
        }
        if (facet.name.len == 0 and self.schema.reservesEmptyName()) {
            // The empty name is reserved for the text index's trigrams.
            return error.InvalidFacetName;
        }
        if (self.schema.sort_fields.len == 0) {
            continue;
        }
        if (self.schema.sortField(facet.name.ptr[0..facet.name.len]) != null) {
            if (Sorted.isMissing(Sorted.parse(facet.value.ptr[0..facet.value.len]))) {
                return error.InvalidSortValue;
            }
        }
    }
}

pub fn deleteDocument(self: *Database, id: u32) !void {
    try self.expectMode(.raw);
    try self.storage.queueDelete(&.fromId(id));
}

// deleteDocument, for the mapped id mode
pub fn deleteKeyed(self: *Database, key: []const u8) !void {
    try self.expectMode(.mapped);
    try self.storage.queueDelete(&try .fromKey(key));
}

// A group of changes that's queued atomically
pub fn changes(self: *Database) Changes {
    return .{ .db = self, .inner = .init(&self.storage, self.allocator) };
}

pub const Changes = struct {
    db: *Database,
    inner: Storage.Changes,

    pub fn deinit(self: *Changes) void {
        self.inner.deinit();
    }

    // How many changes would be committed
    pub fn len(self: *const Changes) usize {
        return self.inner.len();
    }

    // See Database.insertDocument. A change that fails validation isn't
    // added, the others stay.
    pub fn insert(self: *Changes, id: u32, facets: fdb.Facets, payload: ?[]const u8) !void {
        try self.db.expectMode(.raw);
        try self.db.validate(facets, true);
        try self.db.validatePayload(payload);
        try self.inner.upsert(&.fromId(id), facets, payload);
    }

    pub fn insertKeyed(self: *Changes, key: []const u8, facets: fdb.Facets, payload: ?[]const u8) !void {
        try self.db.expectMode(.mapped);
        const doc: Storage.DocRef = try .fromKey(key);
        try self.db.validate(facets, true);
        try self.db.validatePayload(payload);
        try self.inner.upsert(&doc, facets, payload);
    }

    pub fn patch(self: *Changes, id: u32, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
        try self.db.expectMode(.raw);
        try self.db.validate(add, true);
        try self.db.validate(remove, false);
        try self.db.validatePayload(payload);
        try self.inner.patch(&.fromId(id), add, remove, payload);
    }

    pub fn patchKeyed(self: *Changes, key: []const u8, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
        try self.db.expectMode(.mapped);
        const doc: Storage.DocRef = try .fromKey(key);
        try self.db.validate(add, true);
        try self.db.validate(remove, false);
        try self.db.validatePayload(payload);
        try self.inner.patch(&doc, add, remove, payload);
    }

    pub fn delete(self: *Changes, id: u32) !void {
        try self.db.expectMode(.raw);
        try self.inner.delete(&.fromId(id));
    }

    pub fn deleteKeyed(self: *Changes, key: []const u8) !void {
        try self.db.expectMode(.mapped);
        try self.inner.delete(&try .fromKey(key));
    }

    // Queues them all (still not visible until update). On success, it's
    // empty and can be reused. On error, nothing was queued.
    pub fn commit(self: *Changes) !void {
        return self.inner.commit();
    }
};

// Applies everything that was queued. Builds the next generation of the
// indexes and then swaps it out as the current one (running queries can safely
// continue to use their generation)
pub fn update(self: *Database) !void {
    return self.builder.update();
}

pub const ChildIterator = struct {
    i: usize = 0,
    ids: []const u32,
    snapshot: *Snapshot,

    pub fn deinit(self: *ChildIterator) void {
        self.snapshot.release();
    }

    // name and value are valid until deinit
    pub fn next(self: *ChildIterator) ?struct { name: []const u8, value: []const u8, count: u64 } {
        if (self.i == self.ids.len) {
            return null;
        }
        const set = self.snapshot.set(self.ids[self.i]);
        self.i += 1;
        return .{ .name = set.facetName(), .value = set.facetValue(), .count = set.count };
    }
};
