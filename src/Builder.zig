const std = @import("std");
const fdb = @import("facetdb");

const tuning = @import("tuning.zig");
const Storage = @import("Storage.zig");
const Transition = @import("Transition.zig");

const Io = std.Io;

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

    const mapped = db.idMode() == .mapped;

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

            const value = try it.value();
            defer Storage.freeValue(value);

            const doc = try db.storage.parseDoc(key, value);
            try doc.facets.expand(allocator, &expanded, &db.schema);
            try transition.change(doc.id, null, expanded.doc());
            if (mapped) {
                try transition.setKey(doc.id, key);
            }
        }

        if (transition.isEmpty() == false) {
            try transition.finish();
            db.current.publish(transition.commit());
        }
    }

    // The doc ids between the ones that were loaded are free, lowest last.
    const snapshot = db.current.get();
    const doc_free = &self.state.doc_free;
    var id = snapshot.doc_len;
    while (id > 0) {
        id -= 1;
        if (snapshot.keys.get(id) == null) {
            try doc_free.append(allocator, id);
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

    var pendings = try db.storage.getPendingDocuments(allocator, schema);
    defer pendings.deinit();
    errdefer pendings.rollback();

    const mapped = db.idMode() == .mapped;

    while (try pendings.next()) |action| {
        switch (action) {
            .delete => |change| {
                try pendings.deleteDocument(change.key);
                try change.old_facets.expand(allocator, &old_keys, schema);
                try transition.change(change.id, old_keys.doc(), null);
                if (mapped) {
                    try transition.setKey(change.id, null);
                }
            },
            .insert => |change| {
                const id = change.id orelse transition.allocDoc();
                try pendings.saveDocument(change.key, id, change.new_facets);
                try change.new_facets.expand(allocator, &new_keys, schema);
                try transition.change(id, null, new_keys.doc());
                if (mapped) {
                    try transition.setKey(id, change.key);
                }
            },
            .update => |change| {
                if (std.mem.eql(u8, change.new_facets.buf, change.old_facets.buf)) {
                    // hasn't changed
                    continue;
                }
                try change.old_facets.expand(allocator, &old_keys, schema);
                try change.new_facets.expand(allocator, &new_keys, schema);
                try transition.change(change.id, old_keys.doc(), new_keys.doc());
                try pendings.saveDocument(change.key, change.id, change.new_facets);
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
