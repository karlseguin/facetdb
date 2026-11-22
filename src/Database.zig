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
    self.indexes = try .init(self);
    errdefer self.indexes.deinit();

    self.builder = .init(self);
    errdefer self.builder.deinit();

    try self.indexes.loadAll();

    return self;
}

pub fn deinit(self: *Database) void {
    self.indexes.deinit();
    self.storage.deinit();
    self.builder.deinit();

    const allocator = self.allocator;
    allocator.destroy(self);
}

// pub fn getFacets(self: *Database) !FacetIterator {
//     return .{
//         .it = try self.storage.getIndexes(),
//     };
// }

// pub fn query(self: *Database, q: *fdb.Query) !void {
//     // WIP
//     var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
//     defer arena_state.deinit();

//     const arena = arena_state.allocator();

//     var max_index_count: usize = 0;
//     for (q.clauses) |c| {
//         max_index_count += c.values.len;
//     }

//     var len: usize = 0;
//     const all_arcs = try arena.alloc(*Index.Arc, max_index_count);

//     defer for (all_arcs[0..len]) |arc| {
//         self.indexes.release(arc);
//     };

//     var scratch: std.ArrayList(u8) = try .initCapacity(arena, 128);
//     for (q.clauses) |c| {
//         defer scratch.clearRetainingCapacity();
//         const name_len = c.name.len + 1; // for the 0 separator
//         try scratch.appendSlice(arena, c.name);
//         try scratch.append(arena, 0);
//         for (c.values) |facet_value| {
//             defer scratch.shrinkRetainingCapacity(name_len);
//             try scratch.appendSlice(arena, facet_value);
//             all_arcs[len] = (try self.indexes.get(scratch.items)) orelse {
//                 continue;
//             };
//             len += 1;
//         }
//     }

//     if (len == 0) {
//         q.diag.ok = false;
//         return;
//     }
//     const arcs = all_arcs[0..len];

//     std.mem.sortUnstable(*Index.Arc, arcs, {}, struct {
//         fn lessThan(_: void, lhs: *Index.Arc, rhs: *Index.Arc) bool {
//             return lhs.index.count() < rhs.index.count();
//         }
//     }.lessThan);

//     // TODO this leaks indexes
//     var result = arcs[0].index;
//     for (arcs[1..]) |arc| {
//         result = try result.intersect(arc.index);
//     }
//     std.debug.print("{f}", .{result});
// }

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

// pub const FacetIterator = struct {
//     it: Storage.Iterator,
//     key: ?[*]u8 = null,

//     pub fn deinit(self: *FacetIterator) void {
//         Storage.free(self.key);
//         self.it.deinit();
//     }

//     pub fn next(self: *FacetIterator) !?struct { name: []const u8, value: []const u8 } {
//         var it = &self.it;
//         if (it.next() == false) {
//             return null;
//         }
//         Storage.free(self.key);
//         self.key = null;

//         const key = try it.key();

//         self.key = key.ptr;
//         const i = std.mem.indexOfScalar(u8, key, 0) orelse return error.InvalidFacet;
//         return .{ .name = key[0..i], .value = key[i + 1 ..] };
//     }
// };
