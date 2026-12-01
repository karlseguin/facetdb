const std = @import("std");
const fdb = @import("facetdb");
const c = @import("tidesdb_c");

const Sorted = @import("Sorted.zig");
const Schema = @import("Snapshot.zig").Schema;
const Transition = @import("Transition.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const CIterator = *c.tidesdb_iter_t;

const meta_pending_key = "p";
const meta_id_mode_key = "i";

// The pending queue is a log where several changes to the same document can be
// queued between updates. The key is the DocRef + u64 sequence, allowing changes
// to be applied in order.
const seq_len = 8;

// How a pending key identifies its document:
// The key for a pending document. When IdMode == .raw, it's the u32 id. When
// IdMode == .mapped, it's the u16 length + external id.
pub const DocRef = struct {
    buf: [2 + fdb.max_key_len]u8 = undefined,
    len: usize = 0,

    pub fn fromId(id: u32) DocRef {
        var self: DocRef = .{ .len = 4 };
        self.buf[0..4].* = @bitCast(id);
        return self;
    }

    pub fn fromKey(key: []const u8) !DocRef {
        if (key.len == 0) {
            return error.InvalidKey;
        }
        if (key.len > fdb.max_key_len) {
            return error.KeyTooLong;
        }
        var self: DocRef = .{ .len = 2 + key.len };
        std.mem.writeInt(u16, self.buf[0..2], @intCast(key.len), .big);
        @memcpy(self.buf[2..][0..key.len], key);
        return self;
    }

    pub fn slice(self: *const DocRef) []const u8 {
        return self.buf[0..self.len];
    }
};

// Always the first part of a change
const Op = enum(u8) {
    delete = 0,
    replace = 1, // followed by the document's FacetKeys
    patch = 2, // followed by a little-endian u32 byte length of the removes, the removes' FacetKeys, then the adds' FacetKeys
};

const Storage = @This();

io: Io,
id_mode: fdb.IdMode,
db: *c.tidesdb_t,
doc_cf: *c.tidesdb_column_family_t,
meta_cf: *c.tidesdb_column_family_t,

pending_state: u1,
pending_mutex: Io.RwLock,
pending_seq: std.atomic.Value(u64),
pending_queued_cf: *c.tidesdb_column_family_t,
pending_upgrade_cf: *c.tidesdb_column_family_t,

pub fn init(io: Io, path: [:0]const u8, id_mode: fdb.IdMode) !Storage {
    const db = blk: {
        var config = c.tidesdb_default_config();
        config.db_path = @constCast(path.ptr);
        config.log_level = c.TDB_LOG_NONE;
        var db: ?*c.tidesdb_t = null;
        try check(c.tidesdb_open(&config, &db));
        break :blk db.?;
    };
    errdefer _ = c.tidesdb_close(db);

    const doc_cf = try getOrCreateColumnFamily(db, "doc");
    const meta_cf = try getOrCreateColumnFamily(db, "meta");
    var pending_queued_cf = try getOrCreateColumnFamily(db, "qpnd");
    var pending_upgrade_cf = try getOrCreateColumnFamily(db, "upnd");

    const pending_state: u1 = blk: {
        var txn: ?*c.tidesdb_txn_t = null;
        try check(c.tidesdb_txn_begin(db, &txn));
        defer c.tidesdb_txn_free(txn);

        const ps = (try getTxn(txn.?, meta_cf, meta_pending_key)) orelse break :blk 0;
        defer c.tidesdb_free(ps.ptr);
        if (ps.len == 1 and ps[0] == 1) {
            std.mem.swap(*c.tidesdb_column_family_t, &pending_queued_cf, &pending_upgrade_cf);
            break :blk 1;
        }
        break :blk 0;
    };

    var self: Storage = .{
        .io = io,
        .db = db,
        .id_mode = id_mode,
        .doc_cf = doc_cf,
        .meta_cf = meta_cf,
        .pending_mutex = .init,
        .pending_seq = .init(0),
        .pending_state = pending_state,
        .pending_queued_cf = pending_queued_cf,
        .pending_upgrade_cf = pending_upgrade_cf,
    };

    try self.checkIdMode();

    // Whatever is still pending was queued before this sequence.
    var seq: u64 = 0;
    for ([_]*c.tidesdb_column_family_t{ pending_queued_cf, pending_upgrade_cf }) |cf| {
        var it = try self.iterator(cf);
        defer it.deinit();
        while (it.next()) {
            const key = try it.key();
            defer free(key.ptr);
            _ = try self.pendingDocRef(key);
            seq = @max(seq, std.mem.readInt(u64, key[key.len - seq_len ..][0..seq_len], .big) + 1);
        }
    }
    self.pending_seq = .init(seq);
    return self;
}

// Once set, the id mode can't change. So we record it in the database and
// enforce it on re-open.
fn checkIdMode(self: *const Storage) !void {
    if (try self.get(self.meta_cf, meta_id_mode_key)) |stored| {
        defer c.tidesdb_free(stored.ptr);
        if (stored.len != 1) {
            return error.InvalidData;
        }
        if (stored[0] != @backingInt(self.id_mode)) {
            return error.IdModeMismatch;
        }
        return;
    }

    for ([_]*c.tidesdb_column_family_t{ self.doc_cf, self.pending_queued_cf, self.pending_upgrade_cf }) |cf| {
        var it = try self.iterator(cf);
        defer it.deinit();
        if (it.hasEntries() and self.id_mode != .raw) {
            return error.IdModeMismatch;
        }
    }
    try self.put(self.meta_cf, meta_id_mode_key, &[_]u8{@backingInt(self.id_mode)});
}

// The DocRef part of a pending key.
fn pendingDocRef(self: *const Storage, key: []const u8) ![]const u8 {
    const ref_len: usize = switch (self.id_mode) {
        .raw => 4,
        .mapped => blk: {
            if (key.len < 2) {
                return error.InvalidData;
            }
            break :blk 2 + @as(usize, std.mem.readInt(u16, key[0..2], .big));
        },
    };
    if (key.len != ref_len + seq_len) {
        return error.InvalidData;
    }
    return key[0..ref_len];
}

// What doc_cf is keyed by: the u32 id (raw) or the key (mapped).
fn docCfKey(self: *const Storage, ref: []const u8) []const u8 {
    return switch (self.id_mode) {
        .raw => ref,
        .mapped => ref[2..],
    };
}

pub const StoredDoc = struct {
    id: u32,
    facets: FacetKeys,
};

// A doc_cf entry. Raw: the key is the id, the value the FacetKeys. Mapped:
// the key is the document's key, the value is its little-endian u32 id
// followed by the FacetKeys.
pub fn parseDoc(self: *const Storage, key: []const u8, value: []const u8) !StoredDoc {
    switch (self.id_mode) {
        .raw => {
            if (key.len != 4) {
                return error.InvalidData;
            }
            return .{ .id = @bitCast(key[0..4].*), .facets = .{ .buf = value } };
        },
        .mapped => {
            if (value.len < 4) {
                return error.InvalidData;
            }
            return .{ .id = std.mem.readInt(u32, value[0..4], .little), .facets = .{ .buf = value[4..] } };
        },
    }
}

pub fn deinit(self: *const Storage) void {
    _ = c.tidesdb_close(self.db);
}

pub fn queueUpsert(self: *Storage, allocator: Allocator, doc: *const DocRef, facets: fdb.Facets) !void {
    const list = facets.ptr[0..facets.len];
    var payload_len: usize = 1;
    for (list) |facet| {
        payload_len += facetKeyLen(facet);
    }
    const data = try allocator.alloc(u8, payload_len);
    defer allocator.free(data);

    data[0] = @backingInt(Op.replace);
    var pos: usize = 1;
    for (list) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    return self.queue(doc, data);
}

pub fn queueDelete(self: *Storage, doc: *const DocRef) !void {
    return self.queue(doc, &.{@backingInt(Op.delete)});
}

// Removes are applied before adds.
pub fn queuePatch(self: *Storage, allocator: Allocator, doc: *const DocRef, add: fdb.Facets, remove: fdb.Facets) !void {
    const adds = add.ptr[0..add.len];
    const removes = remove.ptr[0..remove.len];

    var remove_len: usize = 0;
    for (removes) |facet| {
        remove_len += facetKeyLen(facet);
    }
    var add_len: usize = 0;
    for (adds) |facet| {
        add_len += facetKeyLen(facet);
    }
    if (remove_len > std.math.maxInt(u32)) {
        return error.PatchTooLarge;
    }

    const data = try allocator.alloc(u8, 5 + remove_len + add_len);
    defer allocator.free(data);

    data[0] = @backingInt(Op.patch);
    std.mem.writeInt(u32, data[1..5], @intCast(remove_len), .little);
    var pos: usize = 5;
    for (removes) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    for (adds) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    return self.queue(doc, data);
}

fn queue(self: *Storage, doc: *const DocRef, data: []const u8) !void {
    const ref = doc.slice();
    var buf: [@sizeOf(DocRef) + seq_len]u8 = undefined;
    @memcpy(buf[0..ref.len], ref);
    const key = buf[0 .. ref.len + seq_len];

    self.pending_mutex.lockSharedUncancelable(self.io);
    defer self.pending_mutex.unlockShared(self.io);
    // Taken with the lock held, so that a change can't end up in a later
    // update than one queued after it.
    std.mem.writeInt(u64, key[ref.len..][0..seq_len], self.pending_seq.fetchAdd(1, .monotonic), .big);
    return self.put(self.pending_queued_cf, key, data);
}

fn facetKeyLen(facet: fdb.Facet) usize {
    return 2 + facet.name.len + 1 + facet.value.len;
}

// u16 length, name, 0, value. Returns how much was written.
fn writeFacetKey(buf: []u8, facet: fdb.Facet) usize {
    const name = facet.name.ptr[0..facet.name.len];
    const value = facet.value.ptr[0..facet.value.len];
    const key_len = name.len + 1 + value.len;

    std.mem.writeInt(u16, buf[0..2], @intCast(key_len), .little);
    @memcpy(buf[2..][0..name.len], name);
    buf[2 + name.len] = 0;
    @memcpy(buf[3 + name.len ..][0..value.len], value);
    return 2 + key_len;
}

pub fn getPendingDocuments(self: *Storage, allocator: Allocator, schema: *const Schema) !PendingDocumentIterator {
    {
        var it = try self.iterator(self.pending_upgrade_cf);
        if (it.hasEntries()) {
            // a previous upgrade failed, we need to re-process pending_upgrade_cf
            return .{
                .it = it,
                .storage = self,
                .schema = schema,
                .allocator = allocator,
                .doc_cf = self.doc_cf,
                .pending_cf = self.pending_upgrade_cf,
            };
        }
        defer it.deinit();
    }

    {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);

        const next_state = ~self.pending_state;
        try self.put(self.meta_cf, meta_pending_key, &[_]u8{next_state});

        std.mem.swap(*c.tidesdb_column_family_t, &self.pending_queued_cf, &self.pending_upgrade_cf);
        self.pending_state = next_state;
    }

    return .{
        .storage = self,
        .schema = schema,
        .allocator = allocator,
        .doc_cf = self.doc_cf,
        .pending_cf = self.pending_upgrade_cf,
        .it = try self.iterator(self.pending_upgrade_cf),
    };
}

// Every committed document, see parseDoc.
pub fn getDocuments(self: *const Storage) !Iterator {
    return self.iterator(self.doc_cf);
}

fn get(self: *const Storage, cf: *c.tidesdb_column_family_t, key: []const u8) !?[]u8 {
    var txn_: ?*c.tidesdb_txn_t = null;
    try check(c.tidesdb_txn_begin(self.db, &txn_));

    const txn = txn_.?;
    defer c.tidesdb_txn_free(txn);
    errdefer _ = c.tidesdb_txn_rollback(txn);
    const raw = try getTxn(txn, cf, key);
    try check(c.tidesdb_txn_commit(txn));
    return raw;
}

fn getTxn(txn: *c.tidesdb_txn_t, cf: *c.tidesdb_column_family_t, key: []const u8) !?[]u8 {
    var size: usize = 0;
    var value: [*c]u8 = undefined;
    const result = c.tidesdb_txn_get(txn, cf, key.ptr, key.len, &value, &size);
    if (result == c.TDB_ERR_NOT_FOUND) {
        return null;
    }
    try check(result);
    return value[0..size];
}

fn put(self: *const Storage, cf: *c.tidesdb_column_family_t, key: []const u8, value: []const u8) !void {
    var txn_: ?*c.tidesdb_txn_t = null;
    try check(c.tidesdb_txn_begin(self.db, &txn_));

    const txn = txn_.?;
    defer c.tidesdb_txn_free(txn);
    errdefer _ = c.tidesdb_txn_rollback(txn);

    try check(c.tidesdb_txn_put(txn, cf, key.ptr, key.len, value.ptr, value.len, 0));
    try check(c.tidesdb_txn_commit(txn));
}

fn iterator(self: *const Storage, cf: *c.tidesdb_column_family_t) !Iterator {
    var txn_: ?*c.tidesdb_txn_t = null;
    try check(c.tidesdb_txn_begin(self.db, &txn_));

    const txn = txn_.?;
    errdefer {
        _ = c.tidesdb_txn_rollback(txn);
        c.tidesdb_txn_free(txn);
    }

    var it: ?*c.tidesdb_iter_t = null;
    try check(c.tidesdb_iter_new(txn, cf, &it));
    check(c.tidesdb_iter_seek_to_first(it.?)) catch |err| switch (err) {
        error.StorageNotFound => {},
        else => return err,
    };

    return .{ .txn = txn, .it = it.? };
}

fn getOrCreateColumnFamily(db: *c.tidesdb_t, name: [:0]const u8) !*c.tidesdb_column_family_t {
    if (c.tidesdb_get_column_family(db, name)) |existing| {
        return existing;
    }
    var config = c.tidesdb_default_column_family_config();
    try check(c.tidesdb_create_column_family(db, name, &config));
    return c.tidesdb_get_column_family(db, name) orelse return error.StorageColumnFamily;
}

const Error = error{
    StorageInvalidArgs,
    StorageLocked,
    StorageMemory,
    StroageIO,
    StorageCorrupted,
    StorageInvalidDatabaseId,
    StorageTxnExpired,
    StorageTxnAborted,
    StorageNotFound,
    StorageUnknown,
    InvalidData,
};
fn check(code: c_int) Error!void {
    return switch (code) {
        c.TDB_SUCCESS => {},
        c.TDB_ERR_INVALID_ARGS => error.StorageInvalidArgs,
        c.TDB_ERR_LOCKED => error.StorageLocked,
        c.TDB_ERR_MEMORY => error.StorageMemory,
        c.TDB_ERR_IO => error.StroageIO,
        c.TDB_ERR_CORRUPTION => error.StorageCorrupted,
        c.TDB_ERR_INVALID_DB => error.StorageInvalidDatabaseId,
        c.TDB_ERR_TXN_EXPIRED => error.StorageTxnExpired,
        c.TDB_ERR_TXN_ABORTED => error.StorageTxnAborted,
        c.TDB_ERR_NOT_FOUND => error.StorageNotFound,
        else => error.StorageUnknown,
    };
}

pub const Iterator = struct {
    txn: *c.tidesdb_txn_t,
    it: *c.tidesdb_iter_t,
    started: bool = false,

    pub fn deinit(self: Iterator) void {
        c.tidesdb_iter_free(self.it);
        c.tidesdb_txn_free(self.txn);
    }

    fn hasEntries(self: *Iterator) bool {
        return c.tidesdb_iter_valid(self.it) == 1;
    }

    pub fn next(self: *Iterator) bool {
        if (self.started) {
            _ = c.tidesdb_iter_next(self.it);
        } else {
            self.started = true;
        }
        return c.tidesdb_iter_valid(self.it) == 1;
    }

    pub fn key(self: Iterator) ![]u8 {
        var l: usize = 0;
        var v: [*c]u8 = undefined;
        try check(c.tidesdb_iter_key(self.it, &v, &l));
        return v[0..l];
    }

    // tidesdb returns a null pointer for an empty value (e.g. a pending
    // delete). That comes back as a static empty slice, which must not be freed:
    // use freeValue.
    pub fn value(self: Iterator) ![]u8 {
        var l: usize = 0;
        var v: [*c]u8 = undefined;
        try check(c.tidesdb_iter_value(self.it, &v, &l));
        if (v == null) {
            return &.{};
        }
        return v[0..l];
    }
};

// Yields one Action per document with pending changes: what it was (from
// doc_cf) and what it is once every change queued for it is applied. A
// document without any facet left doesn't exist.
const PendingDocumentIterator = struct {
    it: Iterator,
    storage: *const Storage,
    allocator: Allocator,
    schema: *const Schema,
    doc_cf: *c.tidesdb_column_family_t,
    pending_cf: *c.tidesdb_column_family_t,
    done: bool = false,

    // What the last Action points to, released on the next call to next.
    // tidesdb buffers:
    held: std.ArrayList([]u8) = .empty,
    // the document's FacetKeys, as changes are applied
    keys: std.ArrayList([]const u8) = .empty,
    // keys, encoded
    encoded: std.ArrayList(u8) = .empty,
    // what saveDocument writes, in mapped id mode
    value: std.ArrayList(u8) = .empty,

    // The facets point into the iterator and are valid until the next call
    // to next.
    const Action = union(enum) {
        delete: Delete,
        insert: Insert,
        update: Update,
    };

    // key is what the document is stored under (its id or its key), id is
    // its doc id.
    const Delete = struct {
        key: []const u8,
        id: u32,
        old_facets: FacetKeys,
    };

    const Insert = struct {
        key: []const u8,
        // null in mapped id mode: the caller assigns one
        id: ?u32,
        new_facets: FacetKeys,
    };

    const Update = struct {
        key: []const u8,
        id: u32,
        new_facets: FacetKeys,
        old_facets: FacetKeys,
    };

    pub fn deinit(self: *PendingDocumentIterator) void {
        self.release();
        self.held.deinit(self.allocator);
        self.keys.deinit(self.allocator);
        self.encoded.deinit(self.allocator);
        self.value.deinit(self.allocator);
        self.it.deinit();
    }

    pub fn commit(self: *PendingDocumentIterator) !void {
        try check(c.tidesdb_txn_commit(self.it.txn));
    }

    pub fn rollback(self: *const PendingDocumentIterator) void {
        _ = c.tidesdb_txn_rollback(self.it.txn);
    }

    fn release(self: *PendingDocumentIterator) void {
        for (self.held.items) |buf| {
            freeValue(buf);
        }
        self.held.clearRetainingCapacity();
    }

    fn hold(self: *PendingDocumentIterator, buf: []u8) !void {
        self.held.append(self.allocator, buf) catch |err| {
            freeValue(buf);
            return err;
        };
    }

    pub fn next(self: *PendingDocumentIterator) !?Action {
        self.release();

        while (self.done == false) {
            if (self.it.next() == false) {
                self.done = true;
                return null;
            }

            const first_key = try self.it.key();
            try self.hold(first_key);
            const ref = try self.storage.pendingDocRef(first_key);
            const doc_key = self.storage.docCfKey(ref);

            const existing: ?StoredDoc = blk: {
                const raw = try getTxn(self.it.txn, self.doc_cf, doc_key) orelse break :blk null;
                try self.hold(raw);
                break :blk try self.storage.parseDoc(doc_key, raw);
            };

            self.keys.clearRetainingCapacity();
            if (existing) |e| {
                var facets = e.facets;
                while (try facets.next()) |key| {
                    try self.keys.append(self.allocator, key);
                }
            }

            try self.applyCurrent();
            while (true) {
                if (self.it.next() == false) {
                    self.done = true;
                    break;
                }
                const key = try self.it.key();
                if (key.len != first_key.len or std.mem.startsWith(u8, key, ref) == false) {
                    // the next document's, leave it for the next call
                    free(key.ptr);
                    self.it.started = false;
                    break;
                }
                try self.hold(key);
                try self.applyCurrent();
            }

            self.encoded.clearRetainingCapacity();
            for (self.keys.items) |key| {
                var len: [2]u8 = undefined;
                std.mem.writeInt(u16, &len, @intCast(key.len), .little);
                try self.encoded.appendSlice(self.allocator, &len);
                try self.encoded.appendSlice(self.allocator, key);
            }
            const new_facets: FacetKeys = .{ .buf = self.encoded.items };

            if (existing) |e| {
                if (new_facets.buf.len == 0) {
                    return .{ .delete = .{ .key = doc_key, .id = e.id, .old_facets = e.facets } };
                }
                return .{ .update = .{ .key = doc_key, .id = e.id, .new_facets = new_facets, .old_facets = e.facets } };
            }
            if (new_facets.buf.len != 0) {
                const id: ?u32 = switch (self.storage.id_mode) {
                    .raw => @bitCast(doc_key[0..4].*),
                    .mapped => null,
                };
                return .{ .insert = .{ .key = doc_key, .id = id, .new_facets = new_facets } };
            }
            // didn't exist and still doesn't
            self.release();
        }
        return null;
    }

    // applies the change the iterator is on to keys
    fn applyCurrent(self: *PendingDocumentIterator) !void {
        const value = try self.it.value();
        try self.hold(value);
        if (value.len == 0) {
            return error.InvalidData;
        }

        const keys = &self.keys;
        const op = std.enums.fromInt(Op, value[0]) orelse return error.InvalidData;
        switch (op) {
            .delete => keys.clearRetainingCapacity(),
            .replace => {
                keys.clearRetainingCapacity();
                var facets: FacetKeys = .{ .buf = value[1..] };
                while (try facets.next()) |key| {
                    try keys.append(self.allocator, key);
                }
            },
            .patch => {
                if (value.len < 5) {
                    return error.InvalidData;
                }
                const remove_len = std.mem.readInt(u32, value[1..5], .little);
                if (value.len - 5 < remove_len) {
                    return error.InvalidData;
                }
                var removes: FacetKeys = .{ .buf = value[5..][0..remove_len] };
                while (try removes.next()) |key| {
                    try self.removeFacet(key);
                }
                var adds: FacetKeys = .{ .buf = value[5 + remove_len ..] };
                while (try adds.next()) |key| {
                    try self.addFacet(key);
                }
            },
        }
    }

    // An empty value removes every value of the facet.
    fn removeFacet(self: *PendingDocumentIterator, key: []const u8) !void {
        const name, const value = try splitKey(key);
        self.removeMatching(name, if (value.len == 0) null else value);
    }

    // A sort field has one value, which an add replaces. Otherwise, adding a
    // value the document already has does nothing.
    fn addFacet(self: *PendingDocumentIterator, key: []const u8) !void {
        const name, const value = try splitKey(key);
        if (self.schema.sortField(name) != null) {
            self.removeMatching(name, null);
        } else {
            for (self.keys.items) |existing| {
                if (isFacet(existing, name) and self.sameValue(existing[name.len + 1 ..], value)) {
                    return;
                }
            }
        }
        try self.keys.append(self.allocator, key);
    }

    // Removes the keys of facet `name` with `value`, or with any value if null.
    fn removeMatching(self: *PendingDocumentIterator, name: []const u8, value: ?[]const u8) void {
        const keys = &self.keys;
        var i: usize = 0;
        while (i < keys.items.len) {
            const existing = keys.items[i];
            if (isFacet(existing, name)) {
                if (value == null or self.sameValue(existing[name.len + 1 ..], value.?)) {
                    _ = keys.orderedRemove(i);
                    continue;
                }
            }
            i += 1;
        }
    }

    fn splitKey(key: []const u8) !struct { []const u8, []const u8 } {
        const name_end = std.mem.indexOfScalar(u8, key, 0) orelse return error.InvalidData;
        return .{ key[0..name_end], key[name_end + 1 ..] };
    }

    fn isFacet(key: []const u8, name: []const u8) bool {
        return key.len > name.len and key[name.len] == 0 and std.mem.startsWith(u8, key, name);
    }

    // Values are the same if they expand to the same keys: with '/' as the
    // separator, "/a//b/" is "a/b".
    fn sameValue(self: *const PendingDocumentIterator, a: []const u8, b: []const u8) bool {
        const sep = self.schema.hierarchy_sep;
        if (sep == 0) {
            return std.mem.eql(u8, a, b);
        }
        var ia = std.mem.tokenizeScalar(u8, a, sep);
        var ib = std.mem.tokenizeScalar(u8, b, sep);
        while (true) {
            const sa = ia.next() orelse return ib.next() == null;
            const sb = ib.next() orelse return false;
            if (std.mem.eql(u8, sa, sb) == false) {
                return false;
            }
        }
    }

    // key is an Action's
    pub fn deleteDocument(self: *const PendingDocumentIterator, key: []const u8) !void {
        try check(c.tidesdb_txn_delete(self.it.txn, self.doc_cf, key.ptr, key.len));
    }

    // key is an Action's, id the document's doc id (see parseDoc)
    pub fn saveDocument(self: *PendingDocumentIterator, key: []const u8, id: u32, facets: FacetKeys) !void {
        const value = switch (self.storage.id_mode) {
            .raw => facets.buf,
            .mapped => blk: {
                self.value.clearRetainingCapacity();
                var id_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &id_buf, id, .little);
                try self.value.appendSlice(self.allocator, &id_buf);
                try self.value.appendSlice(self.allocator, facets.buf);
                break :blk self.value.items;
            },
        };
        try check(c.tidesdb_txn_put(self.it.txn, self.doc_cf, key.ptr, key.len, value.ptr, value.len, 0));
    }

    pub fn finish(self: *const PendingDocumentIterator) !void {
        const start = [1]u8{0};
        try check(c.tidesdb_txn_delete_range(self.it.txn, self.pending_cf, &start, 1, null, 0));
    }
};

pub const FacetKeys = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn next(self: *FacetKeys) !?[]const u8 {
        if (self.pos == self.buf.len) {
            return null;
        }
        if (self.buf.len - self.pos < 2) {
            return error.InvalidData;
        }
        const len = std.mem.readInt(u16, self.buf[self.pos..][0..2], .little);
        const start = self.pos + 2;
        if (self.buf.len - start < len) {
            return error.InvalidData;
        }
        self.pos = start + len;
        return self.buf[start..self.pos];
    }

    // Fills `out` with FacetKeys expanded to their full hierachy. name:a/b/c
    // gives name:a, name:a/b and name:a/b/c. Empty segments are skipped, so
    // name:/a//b/ gives name:a and name:a/b.
    //
    // Sort fields aren't keys, they're parsed into out.values. The last one
    // wins if a field is repeated.
    pub fn expand(self: FacetKeys, allocator: Allocator, out: *Expanded, schema: *const Schema) !void {
        const sep = schema.hierarchy_sep;
        out.keys.clearRetainingCapacity();
        out.scratch.clearRetainingCapacity();

        try out.values.resize(allocator, schema.sort_fields.len);
        @memset(out.values.items, Sorted.missing);

        // Keys with empty segments are rebuilt in scratch. They're never longer
        // than the raw key.
        try out.scratch.ensureTotalCapacity(allocator, self.buf.len);

        var it: FacetKeys = .{ .buf = self.buf };
        while (try it.next()) |key| {
            // our name:value separator is 0, we use ':' in documentation because
            // it's easier.
            const name_end = std.mem.indexOfScalar(u8, key, 0) orelse return error.InvalidData;
            const value = key[name_end + 1 ..];

            if (schema.sort_fields.len != 0) {
                if (schema.sortField(key[0..name_end])) |field| {
                    out.values.items[field] = Sorted.parse(value);
                    continue;
                }
            }

            var segments = std.mem.tokenizeScalar(u8, value, sep);
            if (hasEmptySegment(value, sep) == false) {
                // every key is a prefix of the raw key
                while (segments.next()) |segment| {
                    const end = @intFromPtr(segment.ptr) - @intFromPtr(key.ptr) + segment.len;
                    try out.keys.append(allocator, key[0..end]);
                }
                continue;
            }

            const scratch = &out.scratch;
            const start = scratch.items.len;
            scratch.appendSliceAssumeCapacity(key[0 .. name_end + 1]);
            var first = true;
            while (segments.next()) |segment| {
                if (first == false) {
                    scratch.appendAssumeCapacity(sep);
                }
                first = false;
                scratch.appendSliceAssumeCapacity(segment);
                try out.keys.append(allocator, scratch.items[start..]);
            }
        }

        const keys = out.keys.items;
        if (keys.len == 0) {
            return;
        }

        // sorted keys makes diffing easier
        std.mem.sortUnstable([]const u8, keys, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        // remove duplicates
        var len: usize = 1;
        for (keys[1..]) |key| {
            if (std.mem.eql(u8, key, keys[len - 1]) == false) {
                keys[len] = key;
                len += 1;
            }
        }
        out.keys.shrinkRetainingCapacity(len);
    }

    fn hasEmptySegment(value: []const u8, sep: u8) bool {
        if (value.len == 0) {
            return true;
        }
        if (value[0] == sep or value[value.len - 1] == sep) {
            return true;
        }
        // indexOfScalar is much faster than indexOf(&.{sep, sep})
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, value, i, sep)) |pos| {
            // can't be the last byte, we checked above
            if (value[pos + 1] == sep) {
                return true;
            }
            i = pos + 1;
        }
        return false;
    }

    // The keys are slices into the FacetKeys' buf and scratch. Reuse it
    // across calls to expand.
    pub const Expanded = struct {
        keys: std.ArrayList([]const u8) = .empty,
        scratch: std.ArrayList(u8) = .empty,
        // one per sort field
        values: std.ArrayList(f64) = .empty,

        pub fn deinit(self: *Expanded, allocator: Allocator) void {
            self.keys.deinit(allocator);
            self.scratch.deinit(allocator);
            self.values.deinit(allocator);
        }

        pub fn doc(self: *const Expanded) Transition.Doc {
            return .{ .keys = self.keys.items, .values = self.values.items };
        }
    };
};

pub fn free(str: ?[*]u8) void {
    c.tidesdb_free(str);
}

// For values from Iterator.value(), which may be a static empty slice.
pub fn freeValue(value: []u8) void {
    if (value.len != 0) {
        c.tidesdb_free(value.ptr);
    }
}
