const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Builder = @This();

db: *fdb.Database,

pub fn init(db: *fdb.Database) Builder {
    return .{
        .db = db,
    };
}

pub fn deinit(self: *Builder) void {
    _ = self;
}

pub fn update(self: *Builder) !void {
    // TODO: only 1 update at a time.

    var db = self.db;

    var collector = Collector.init(db);
    defer collector.deinit();

    var it = try db.storage.getPendingDocuments();
    defer it.deinit();
    errdefer it.rollback();

    while (try it.next()) |action| {
        switch (action) {
            .delete => |change| {
                defer change.deinit();
                try it.deleteDocument(change.id);
            },
            .insert => |change| {
                defer change.deinit();
                try it.saveDocument(change.id, change.new_facets);
            },
            .update => |change| {
                defer change.deinit();
                if (std.mem.eql(u8, change.new_facets.buf, change.old_facets.buf)) {
                    // hasn't changed
                    continue;
                }
                try it.saveDocument(change.id, change.new_facets);
            },
        }
        // defer entry.deinit();

        // const pending = entry.typed;
        // const doc = pending.document;
        // const id = doc.id;

        // const existing = try it.getExisting(id);
        // defer if (existing) |e| {
        //     e.deinit();
        // };

        // if (existing) |e| {
        //     const existing_doc = e.typed;
        //     const facets = existing_doc.facets;
        //     for (facets.ptr[0..facets.len]) |facet| {
        //         // TODO we don't have to remove things that are in the update
        //         try collector.removeFromFacet(id, facet);
        //     }
        // }

        // if (pending.delete) {
        //     if (existing == null) {
        //         // it was never added
        //         continue;
        //     }
        //     // TODO:
        //     // try it.removeDocument(id);
        // } else {
        //     const facets = doc.facets;
        //     for (facets.ptr[0..facets.len]) |facet| {
        //         try collector.addToFacet(id, facet);
        //     }
        // }
    }
    try it.finish();
    try it.commit();

    // TODO: persist all collected indexes
    // clear updated index from the db's index cache
}

const Collector = struct {
    db: *fdb.Database,
    allocator: Allocator,
    scrap: ArenaAllocator,
    indexes: std.StringHashMapUnmanaged(Index),

    fn init(db: *fdb.Database) Collector {
        return .{
            .db = db,
            .indexes = .empty,
            .allocator = db.allocator,
            .scrap = .init(db.allocator),
        };
    }

    fn deinit(self: *Collector) void {
        const allocator = self.allocator;
        var it = self.indexes.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit();
        }
        self.indexes.deinit(allocator);
        self.scrap.deinit();
    }

    fn removeFromFacet(self: *Collector, id: u32, facet: fdb.Facet) !void {
        const idx = try self.loadIndex(facet);
        idx.remove(id);
    }

    fn addToFacet(self: *Collector, id: u32, facet: fdb.Facet) !void {
        const idx = try self.loadIndex(facet);
        idx.add(id);
    }

    fn loadIndex(self: *Collector, facet: fdb.Facet) !Index {
        defer self.resetScrap();

        const key = try facet.key(self.scrap.allocator());
        const gop = try self.indexes.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            // we've already loaded this index this run
            return gop.value_ptr.*;
        }

        const index = blk: {
            if (self.db.indexes.getCached(key)) |cached| {
                break :blk try cached.clone();
            }
            break :blk (try self.db.indexes.load(key)) orelse Index.init();
        };

        gop.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
            _ = self.indexes.remove(key);
            return err;
        };

        gop.value_ptr.* = index;
        return index;
    }

    fn resetScrap(self: *Collector) void {
        _ = self.scrap.reset(.retain_capacity);
    }
};
