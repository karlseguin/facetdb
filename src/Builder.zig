const std = @import("std");
const fdb = @import("facetdb");

const tuning = @import("tuning.zig");
const Storage = @import("Storage.zig");
const Snapshot = @import("Snapshot.zig");
const Transition = @import("Transition.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Builder = @This();

db: *fdb.Database,
update_mutex: Io.Mutex,
// Only used with update_mutex held
state: Transition.State,

pub fn init(db: *fdb.Database) Builder {
    return .{
        .db = db,
        .update_mutex = .init,
        .state = .init(db.allocator),
    };
}

pub fn deinit(self: *Builder) void {
    self.state.deinit();
}

// Called once, at startup, before any other thread has access.
pub fn load(self: *Builder) !void {
    const db = self.db;
    const allocator = db.allocator;

    var expanded: Storage.FacetKeys.Expanded = .{};
    defer expanded.deinit(allocator);

    var it = try db.storage.getDocuments();
    defer it.deinit();

    var more = true;
    while (more) {
        var transition: Transition = try .init(allocator, &db.schema, &self.state, db.current.get());
        defer transition.deinit();

        // In batches: what a Transition collects is larger than the indexes
        // it produces.
        var count: usize = 0;
        while (count < tuning.load_batch) : (count += 1) {
            if (it.next() == false) {
                more = false;
                break;
            }
            const key = try it.key();
            defer Storage.free(key.ptr);
            if (key.len != 4) {
                return error.InvalidData;
            }
            const id: u32 = @bitCast(key[0..4].*);

            const value = try it.value();
            defer Storage.freeValue(value);

            const facets: Storage.FacetKeys = .{ .buf = value };
            try facets.expand(allocator, &expanded, &db.schema);
            try transition.change(id, null, expanded.doc());
        }

        if (transition.isEmpty() == false) {
            try transition.finish();
            db.current.publish(transition.commit());
        }
    }
}

pub fn update(self: *Builder) !void {
    var db = self.db;

    self.update_mutex.lockUncancelable(db.io);
    defer self.update_mutex.unlock(db.io);

    const allocator = db.allocator;
    const schema = &db.schema;

    // We're the only one that replaces it, so there's no need to acquire it.
    var transition: Transition = try .init(allocator, schema, &self.state, db.current.get());
    defer transition.deinit();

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
                try old_facets.expand(allocator, &old_keys, schema);
                try transition.change(document_id, old_keys.doc(), null);
            },
            .insert => |change| {
                defer change.deinit();
                const document_id = change.id;
                try pendings.saveDocument(document_id, change.new_facets);

                try change.new_facets.expand(allocator, &new_keys, schema);
                try transition.change(document_id, null, new_keys.doc());
            },
            .update => |change| {
                defer change.deinit();
                if (std.mem.eql(u8, change.new_facets.buf, change.old_facets.buf)) {
                    // hasn't changed
                    continue;
                }

                const document_id = change.id;
                try change.old_facets.expand(allocator, &old_keys, schema);
                try change.new_facets.expand(allocator, &new_keys, schema);
                try transition.change(document_id, old_keys.doc(), new_keys.doc());
                try pendings.saveDocument(document_id, change.new_facets);
            },
        }
    }

    if (transition.isEmpty()) {
        try pendings.finish();
        return pendings.commit();
    }

    // Everything that can fail about the next generation happens here...
    try transition.finish();

    try pendings.finish();
    try pendings.commit();

    // ...because, once committed, memory has to match what's stored.
    db.current.publish(transition.commit());
}
