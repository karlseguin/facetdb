const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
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
    };
    self.indexes = .init(self);
    errdefer self.indexes.deinit();

    self.builder = .init(self);
    errdefer self.builder.deinit();

    return self;
}

pub fn deinit(self: *Database) void {
    self.indexes.deinit();
    self.storage.deinit();
    self.builder.deinit();

    const allocator = self.allocator;
    allocator.destroy(self);
}

pub fn query(self: *Database, facet_names: []const []const u8) !void {
    // WIP
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    var len: usize = 0;
    const arcs = try arena.alloc(*Index.Arc, facet_names.len);

    defer for (arcs[0..len]) |arc| {
        self.indexes.release(arc);
    };

    for (facet_names) |name| {
        arcs[len] = (try self.indexes.get(name)) orelse continue;
        len += 1;
    }

    if (len == 0) {
        return;
    }
    var result = arcs[0].index;
    for (arcs[1..len]) |arc| {
        result = try result.intersect(arc.index);
    }
    std.debug.print("{f}", .{result});
}

pub fn insertDocument(self: *Database, id: u32, facets: fdb.Facets) !void {
    // TODO: facet name.len + value.len < std.math.maxInt(u16) - 1
    try self.storage.queueUpsert(self.allocator, id, facets);
}

pub fn deleteDocument(self: *Database, id: u32) !void {
    try self.storage.queueDelete(id);
}

pub fn getIndex(self: *Database, key: []const u8) !?Index {
    return self.indexes.getOrLoad(key);
}

pub fn update(self: *Database) !void {
    return self.builder.update();
}

const Pending = extern struct {
    id: u32,
    facets: fdb.Facets,
};
