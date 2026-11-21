const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Builder = @This();

db: *fdb.Database,
update_mutex: Io.Mutex,

pub fn init(db: *fdb.Database) Builder {
    return .{
        .db = db,
        .update_mutex = .init,
    };
}

pub fn deinit(self: *Builder) void {
    _ = self;
}

pub fn update(self: *Builder) !void {
    var db = self.db;

    self.update_mutex.lockUncancelable(db.io);
    defer self.update_mutex.unlock(db.io);

    var collector = Collector.init(db);
    defer collector.deinit();

    var pendings = try db.storage.getPendingDocuments();
    defer pendings.deinit();
    errdefer pendings.rollback();

    while (try pendings.next()) |action| {
        switch (action) {
            .delete => |change| {
                defer change.deinit();
                const document_id = change.id;
                try pendings.deleteDocument(document_id);

                var old_facets = change.old_facets orelse continue;
                while (try old_facets.next()) |facet| {
                    try collector.removeFromFacet(document_id, facet);
                }
            },
            .insert => |change| {
                defer change.deinit();
                const document_id = change.id;
                try pendings.saveDocument(document_id, change.new_facets);
                var new_facets = change.new_facets;
                while (try new_facets.next()) |facet| {
                    try collector.addToFacet(document_id, facet);
                }
            },
            .update => |change| {
                defer change.deinit();
                if (std.mem.eql(u8, change.new_facets.buf, change.old_facets.buf)) {
                    // hasn't changed
                    continue;
                }

                const document_id = change.id;

                var old_facets = change.old_facets;
                var new_facets = change.new_facets;
                while (try old_facets.next()) |k| {
                    if (new_facets.contains(k) == false) {
                        try collector.removeFromFacet(document_id, k);
                    }
                }
                while (try new_facets.next()) |k| {
                    if (old_facets.contains(k) == false) {
                        try collector.addToFacet(document_id, k);
                    }
                }
                try pendings.saveDocument(document_id, change.new_facets);
            },
        }
    }

    var arena: std.heap.ArenaAllocator = .init(db.allocator);
    defer arena.deinit();

    {
        var it = collector.indexes.iterator();
        while (it.next()) |kv| {
            const idx = kv.value_ptr.*.?;
            if (idx.isEmpty()) {
                try pendings.deleteIndex(kv.key_ptr.*);
            } else {
                idx.optimize();
                defer _ = arena.reset(.retain_capacity);
                const serialized = try idx.serialize(arena.allocator());
                try pendings.saveIndex(kv.key_ptr.*, serialized);
            }
        }
    }
    try pendings.finish();
    try pendings.commit();

    // commit before updating the cache, so that any in-flight cache loads
    // see the latest version

    {
        var it = collector.indexes.iterator();
        while (it.next()) |kv| {
            if (db.indexes.update(kv.key_ptr.*, kv.value_ptr.*.?)) {
                kv.value_ptr.* = null;
            }
        }
    }
}

const Collector = struct {
    db: *fdb.Database,
    allocator: Allocator,
    // only null in the last phase, to prevent freeing one that update hands
    // to the db's index cache
    indexes: std.StringHashMapUnmanaged(?Index),

    fn init(db: *fdb.Database) Collector {
        return .{
            .db = db,
            .indexes = .empty,
            .allocator = db.allocator,
        };
    }

    fn deinit(self: *Collector) void {
        const allocator = self.allocator;
        var it = self.indexes.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            if (kv.value_ptr.*) |idx| {
                // it would be null if we would have handed it to the db.indexes
                // when we updated the cache
                idx.deinit();
            }
        }
        self.indexes.deinit(allocator);
    }

    fn removeFromFacet(self: *Collector, id: u32, key: []const u8) !void {
        const idx = try self.loadIndex(key);
        Index.c.roaring_bitmap_remove(idx.handle, id);
    }

    fn addToFacet(self: *Collector, id: u32, key: []const u8) !void {
        const idx = try self.loadIndex(key);
        Index.c.roaring_bitmap_add(idx.handle, id);
    }

    fn loadIndex(self: *Collector, key: []const u8) !Index {
        const gop = try self.indexes.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            // We've already loaded the index upgrade run
            // this is only nulled in the last phase, at which point loadIndex
            // isn't called. So this is always safe to unwrap
            return gop.value_ptr.*.?;
        }
        errdefer _ = self.indexes.remove(key);

        const index = (try self.db.indexes.load(key)) orelse Index.init();
        errdefer index.deinit();

        gop.key_ptr.* = try self.allocator.dupe(u8, key);
        gop.value_ptr.* = index;
        return index;
    }
};
