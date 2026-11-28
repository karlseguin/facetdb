const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
const Set = Index.Set;
const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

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

    const allocator = db.allocator;
    const sep = db.hierarchy_sep;

    var old_keys: Storage.FacetKeys.Expanded = .{};
    defer old_keys.deinit(allocator);

    var new_keys: Storage.FacetKeys.Expanded = .{};
    defer new_keys.deinit(allocator);

    var pendings = try db.storage.getPendingDocuments();
    defer pendings.deinit();
    errdefer pendings.rollback();

    while (try pendings.next()) |action| {
        switch (action) {
            .delete => |change| {
                defer change.deinit();
                const document_id = change.id;
                try pendings.deleteDocument(document_id);

                const old_facets = change.old_facets orelse continue;
                try old_facets.expand(allocator, &old_keys, sep);
                for (old_keys.keys.items) |key| {
                    try collector.removeFromFacet(document_id, key);
                }
            },
            .insert => |change| {
                defer change.deinit();
                const document_id = change.id;
                try pendings.saveDocument(document_id, change.new_facets);

                try change.new_facets.expand(allocator, &new_keys, sep);
                for (new_keys.keys.items) |key| {
                    try collector.addToFacet(document_id, key);
                }
            },
            .update => |change| {
                defer change.deinit();
                if (std.mem.eql(u8, change.new_facets.buf, change.old_facets.buf)) {
                    // hasn't changed
                    continue;
                }

                const document_id = change.id;
                try change.old_facets.expand(allocator, &old_keys, sep);
                try change.new_facets.expand(allocator, &new_keys, sep);

                // both are sorted and deduped
                const old = old_keys.keys.items;
                const new = new_keys.keys.items;
                var i: usize = 0;
                var j: usize = 0;
                while (i < old.len and j < new.len) {
                    switch (std.mem.order(u8, old[i], new[j])) {
                        .eq => {
                            i += 1;
                            j += 1;
                        },
                        .lt => {
                            try collector.removeFromFacet(document_id, old[i]);
                            i += 1;
                        },
                        .gt => {
                            try collector.addToFacet(document_id, new[j]);
                            j += 1;
                        },
                    }
                }
                for (old[i..]) |key| {
                    try collector.removeFromFacet(document_id, key);
                }
                for (new[j..]) |key| {
                    try collector.addToFacet(document_id, key);
                }
                try pendings.saveDocument(document_id, change.new_facets);
            },
        }
    }

    const sets = try collector.sets(db.allocator);
    defer db.allocator.free(sets);

    for (sets) |set| {
        set.optimize();
    }

    db.indexes.structure_mutex.lockUncancelable(db.io);
    defer db.indexes.structure_mutex.unlock(db.io);

    // After this, publishing is infallible.
    var plan = try db.indexes.prepare(sets);
    defer plan.deinit(allocator);

    try pendings.finish();
    try pendings.commit();

    db.indexes.publish(&plan);
    // ownership of every set was handed to db.indexes
    collector.indexes.clearRetainingCapacity();
}

const Collector = struct {
    db: *fdb.Database,
    allocator: Allocator,
    // The sets are private to the builder (ref == 1) until published.
    indexes: Set.Map,

    fn init(db: *fdb.Database) Collector {
        return .{
            .db = db,
            .indexes = .empty,
            .allocator = db.allocator,
        };
    }

    fn deinit(self: *Collector) void {
        const allocator = self.allocator;
        var it = self.indexes.keyIterator();
        while (it.next()) |set| {
            set.*.deinit(allocator);
        }
        self.indexes.deinit(allocator);
    }

    fn sets(self: *const Collector, allocator: Allocator) ![]*Set {
        const result = try allocator.alloc(*Set, self.indexes.count());
        var it = self.indexes.keyIterator();
        var i: usize = 0;
        while (it.next()) |set| : (i += 1) {
            result[i] = set.*;
        }
        return result;
    }

    fn removeFromFacet(self: *Collector, id: u32, key: []const u8) !void {
        const set = try self.loadIndex(key);
        switch (set.kind) {
            .roaring => Index.c.roaring_bitmap_remove(set.data.roaring, id),
        }
    }

    fn addToFacet(self: *Collector, id: u32, key: []const u8) !void {
        const set = try self.loadIndex(key);
        switch (set.kind) {
            .roaring => Index.c.roaring_bitmap_add(set.data.roaring, id),
        }
    }

    fn loadIndex(self: *Collector, key: []const u8) !*Set {
        const allocator = self.allocator;
        const gop = try self.indexes.getOrPutAdapted(allocator, key, Set.NameContext.init(key));
        if (gop.found_existing) {
            // We've already loaded the index during this upgrade run
            return gop.key_ptr.*;
        }
        errdefer self.indexes.removeByPtr(gop.key_ptr);

        const set = blk: {
            const published = self.db.indexes.get(key) orelse break :blk try Set.init(allocator, key);
            defer published.deinit(allocator);
            break :blk try published.clone(allocator);
        };

        gop.key_ptr.* = set;
        return set;
    }
};
