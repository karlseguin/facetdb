const std = @import("std");
const fdb = @import("facetdb");
const c = @import("tidesdb_c");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const CIterator = *c.tidesdb_iter_t;

const meta_pending_key = "p";

const Storage = @This();

io: Io,
db: *c.tidesdb_t,
doc_cf: *c.tidesdb_column_family_t,
idx_cf: *c.tidesdb_column_family_t,
meta_cf: *c.tidesdb_column_family_t,

pending_state: u1,
pending_mutex: Io.RwLock,
pending_queued_cf: *c.tidesdb_column_family_t,
pending_upgrade_cf: *c.tidesdb_column_family_t,

pub const Data = struct {
    data: []const u8,

    pub fn deinit(self: Data) void {
        c.tidesdb_free(@constCast(self.data.ptr));
    }
};

pub fn init(io: Io, path: [:0]const u8) !Storage {
    const db = blk: {
        var config = c.tidesdb_default_config();
        config.db_path = @constCast(path.ptr);
        config.log_level = c.TDB_LOG_NONE;
        var db: ?*c.tidesdb_t = null;
        try check(c.tidesdb_open(&config, &db));
        break :blk db.?;
    };
    errdefer _ = c.tidesdb_close(db);

    const idx_cf = try getOrCreateColumnFamily(db, "idx");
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

    return .{
        .io = io,
        .db = db,
        .idx_cf = idx_cf,
        .doc_cf = doc_cf,
        .meta_cf = meta_cf,
        .pending_mutex = .init,
        .pending_state = pending_state,
        .pending_queued_cf = pending_queued_cf,
        .pending_upgrade_cf = pending_upgrade_cf,
    };
}

pub fn deinit(self: *const Storage) void {
    _ = c.tidesdb_close(self.db);
}

pub fn queueUpsert(self: *Storage, allocator: Allocator, id: u32, facets: fdb.Facets) !void {
    var payload_len: usize = 0;
    for (facets.ptr[0..facets.len]) |facet| {
        payload_len += 2 + facet.name.len + 1 + facet.value.len;
    }
    var data = try allocator.alloc(u8, payload_len);
    defer allocator.free(data);

    var buf = data[0..];
    for (facets.ptr[0..facets.len]) |facet| {
        const name = facet.name.ptr[0..facet.name.len];
        const value = facet.value.ptr[0..facet.value.len];
        const key_len = name.len + 1 + value.len;

        std.mem.writeInt(u16, buf[0..2], @intCast(key_len), .little);
        @memcpy(buf[2..][0..name.len], name);
        buf[2 + name.len] = 0;
        @memcpy(buf[3 + name.len ..][0..value.len], value);
        buf = buf[2 + key_len ..];
    }

    const id_buf: [4]u8 = @bitCast(id);

    self.pending_mutex.lockSharedUncancelable(self.io);
    defer self.pending_mutex.unlockShared(self.io);
    return self.put(self.pending_queued_cf, &id_buf, data);
}

pub fn queueDelete(self: *Storage, id: u32) !void {
    const id_buf: [4]u8 = @bitCast(id);

    self.pending_mutex.lockSharedUncancelable(self.io);
    defer self.pending_mutex.unlockShared(self.io);
    return self.put(self.pending_queued_cf, &id_buf, &.{});
}

pub fn getPendingDocuments(self: *Storage) !PendingDocumentIterator {
    {
        var it = try self.iterator(self.pending_upgrade_cf);
        if (it.hasEntries()) {
            // a previous upgrade failed, we need to re-process pending_upgrade_cf
            return .{
                .it = it,
                .doc_cf = self.doc_cf,
                .idx_cf = self.idx_cf,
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
        .doc_cf = self.doc_cf,
        .idx_cf = self.idx_cf,
        .pending_cf = self.pending_upgrade_cf,
        .it = try self.iterator(self.pending_upgrade_cf),
    };
}

pub fn getIndex(self: *const Storage, name: []const u8) !?Data {
    return self.get(self.idx_cf, name);
}

pub fn insertIndex(self: *const Storage, name: []const u8, data: []const u8) !void {
    return self.put(self.idx_cf, name, data);
}

pub fn getIndexes(self: *const Storage) !Iterator {
    return self.iterator(self.idx_cf);
}

fn get(self: *const Storage, cf: *c.tidesdb_column_family_t, key: []const u8) !?Data {
    var txn_: ?*c.tidesdb_txn_t = null;
    try check(c.tidesdb_txn_begin(self.db, &txn_));

    const txn = txn_.?;
    defer c.tidesdb_txn_free(txn);
    errdefer _ = c.tidesdb_txn_rollback(txn);
    const raw = try getTxn(txn, cf, key);
    try check(c.tidesdb_txn_commit(txn));
    return if (raw) |r| .{ .data = r } else null;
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

pub const Error = error{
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

    pub fn hasEntries(self: *Iterator) bool {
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

    pub fn value(self: Iterator) ![]u8 {
        var l: usize = 0;
        var v: [*c]u8 = undefined;
        try check(c.tidesdb_iter_value(self.it, &v, &l));
        return v[0..l];
    }
};

const PendingDocumentIterator = struct {
    it: Iterator,
    doc_cf: *c.tidesdb_column_family_t,
    idx_cf: *c.tidesdb_column_family_t,
    pending_cf: *c.tidesdb_column_family_t,

    const Action = union(enum) {
        delete: Delete,
        insert: Insert,
        update: Update,
    };

    const Delete = struct {
        id: u32,
        old_facets: ?FacetKeys,
        _id_ptr: [*c]u8,

        pub fn deinit(self: *const Delete) void {
            c.tidesdb_free(@constCast(self._id_ptr));
            if (self.old_facets) |ef| {
                c.tidesdb_free(@constCast(ef.buf.ptr));
            }
        }
    };

    const Insert = struct {
        id: u32,
        new_facets: FacetKeys,
        _id_ptr: [*c]u8,

        pub fn deinit(self: *const Insert) void {
            c.tidesdb_free(@constCast(self._id_ptr));
            c.tidesdb_free(@constCast(self.new_facets.buf.ptr));
        }
    };

    const Update = struct {
        id: u32,
        new_facets: FacetKeys,
        old_facets: FacetKeys,
        _id_ptr: [*c]u8,

        pub fn deinit(self: *const Update) void {
            c.tidesdb_free(@constCast(self._id_ptr));
            c.tidesdb_free(@constCast(self.new_facets.buf.ptr));
            c.tidesdb_free(@constCast(self.old_facets.buf.ptr));
        }
    };

    pub fn deinit(self: *const PendingDocumentIterator) void {
        self.it.deinit();
    }

    pub fn commit(self: *PendingDocumentIterator) !void {
        try check(c.tidesdb_txn_commit(self.it.txn));
    }

    pub fn rollback(self: *const PendingDocumentIterator) void {
        _ = c.tidesdb_txn_rollback(self.it.txn);
    }

    pub fn next(self: *PendingDocumentIterator) !?Action {
        if (self.it.next() == false) {
            return null;
        }
        const key = try self.it.key();
        errdefer c.tidesdb_free(@constCast(key.ptr));

        const id: u32 = @bitCast(key[0..4].*);

        const value = try self.it.value();
        errdefer c.tidesdb_free(@constCast(value.ptr));

        const existing = try getTxn(self.it.txn, self.doc_cf, key);
        errdefer if (existing) |e| {
            c.tidesdb_free(@constCast(e.ptr));
        };

        if (value.len == 0) {
            c.tidesdb_free(@constCast(value.ptr));
            return .{ .delete = .{
                .id = id,
                .old_facets = if (existing) |e| .{ .buf = e } else null,
                ._id_ptr = @constCast(key.ptr),
            } };
        }

        if (existing) |e| {
            return .{ .update = .{
                .id = id,
                .new_facets = .{ .buf = value },
                .old_facets = .{ .buf = e },
                ._id_ptr = @constCast(key).ptr,
            } };
        }
        return .{ .insert = .{
            .id = id,
            .new_facets = .{ .buf = value },
            ._id_ptr = @constCast(key).ptr,
        } };
    }

    pub fn deleteDocument(self: *const PendingDocumentIterator, id: u32) !void {
        const id_buf: [4]u8 = @bitCast(id);
        try check(c.tidesdb_txn_delete(self.it.txn, self.doc_cf, &id_buf, 4));
    }

    pub fn saveDocument(self: *const PendingDocumentIterator, id: u32, facets: FacetKeys) !void {
        const id_buf: [4]u8 = @bitCast(id);
        try check(c.tidesdb_txn_put(self.it.txn, self.doc_cf, &id_buf, 4, facets.buf.ptr, facets.buf.len, 0));
    }

    pub fn finish(self: *const PendingDocumentIterator) !void {
        const start = [1]u8{0};
        try check(c.tidesdb_txn_delete_range(self.it.txn, self.pending_cf, &start, 1, null, 0));
    }

    pub fn saveIndex(self: *const PendingDocumentIterator, name: []const u8, data: []const u8) !void {
        try check(c.tidesdb_txn_put(self.it.txn, self.idx_cf, name.ptr, name.len, data.ptr, data.len, 0));
    }

    pub fn deleteIndex(self: *const PendingDocumentIterator, name: []const u8) !void {
        try check(c.tidesdb_txn_delete(self.it.txn, self.idx_cf, name.ptr, name.len));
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

    pub fn contains(self: *FacetKeys, needle: []const u8) bool {
        // todo: if facets were sorted, this would be faster
        // or..indexOf ?
        const restore = self.pos;
        defer self.pos = restore;
        self.pos = 0;

        while (true) {
            const value = (self.next() catch return false) orelse return false;
            if (std.mem.eql(u8, needle, value)) {
                return true;
            }
        }
    }
};

pub fn free(str: ?[*]u8) void {
    c.tidesdb_free(str);
}
