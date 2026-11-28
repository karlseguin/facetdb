const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
const Filter = @import("Filter.zig");
const Builder = @import("Builder.zig");
const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Database = @This();

io: Io,
builder: Builder,
storage: Storage,
allocator: Allocator,
indexes: Index.Lookup,
hierarchy_sep: u8,

pub fn init(io: Io, allocator: Allocator, config: fdb.Config) !*Database {
    const storage = try Storage.init(io, config.db_path);
    errdefer storage.deinit();

    const self = try allocator.create(Database);
    errdefer allocator.destroy(self);

    self.* = .{
        .io = io,
        .storage = storage,
        .allocator = allocator,
        .builder = undefined,
        .indexes = undefined,
        .hierarchy_sep = config.hierarchy_sep,
    };
    self.indexes = try .init(self);
    errdefer self.indexes.deinit();

    self.builder = .init(self);
    errdefer self.builder.deinit();

    try self.indexes.loadAll();
    try self.indexes.preload(config.preload_children);

    return self;
}

pub fn deinit(self: *Database) void {
    self.indexes.deinit();
    self.storage.deinit();
    self.builder.deinit();

    const allocator = self.allocator;
    allocator.destroy(self);
}

pub fn query(self: *Database, q: *Filter.Query) !void {
    if (try Filter.evaluate(self.allocator, &self.indexes, q.clauses)) |set| {
        set.deinit(self.allocator);
    }
}

// The direct children of a node, sorted by name. value "" is the facet's top
// level.
pub fn children(self: *Database, name: []const u8, value: []const u8) !ChildIterator {
    if (value.len == 0) {
        return .{ .lookup = &self.indexes, .list = try self.indexes.getChildren(name) };
    }

    const parent = try std.mem.concat(self.allocator, u8, &.{ name, "\x00", value });
    defer self.allocator.free(parent);
    return .{ .lookup = &self.indexes, .list = try self.indexes.getChildren(parent) };
}

pub fn insertDocument(self: *Database, id: u32, facets: fdb.Facets) !void {
    // TODO: facet name.len + value.len < std.math.maxInt(u16) - 1
    try self.storage.queueUpsert(self.allocator, id, facets);
}

pub fn deleteDocument(self: *Database, id: u32) !void {
    try self.storage.queueDelete(id);
}

pub fn update(self: *Database) !void {
    return self.builder.update();
}

const Pending = extern struct {
    id: u32,
    facets: fdb.Facets,
};

pub const FacetIterator = struct {
    it: Index.Lookup.Iterator,

    pub fn deinit(self: *FacetIterator) void {
        self.it.deinit();
    }

    // name and value are valid until deinit
    pub fn next(self: *FacetIterator) ?struct { name: []const u8, value: []const u8, count: u64 } {
        const set = self.it.next() orelse return null;
        return .{
            .name = set.facetName(),
            .value = set.facetValue(),
            .count = set.count(),
        };
    }
};

pub const ChildIterator = struct {
    i: usize = 0,
    lookup: *Index.Lookup,
    list: *Index.Children,

    pub fn deinit(self: *ChildIterator) void {
        self.list.deinit(self.lookup.allocator);
    }

    // name and value are valid until deinit
    pub fn next(self: *ChildIterator) ?struct { name: []const u8, value: []const u8, count: u64 } {
        const names = self.list.names;
        while (self.i < names.len) {
            const key = names[self.i];
            self.i += 1;

            // removed by an update since we got the list
            const set = self.lookup.get(key) orelse continue;
            defer set.deinit(self.lookup.allocator);

            const sep = std.mem.indexOfScalar(u8, key, 0).?;
            return .{ .name = key[0..sep], .value = key[sep + 1 ..], .count = set.count() };
        }
        return null;
    }
};
