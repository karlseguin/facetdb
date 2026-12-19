const std = @import("std");

const fdb = @import("facetdb");
const Sqlite = @import("Sqlite.zig");

const bytes = @import("bytes.zig");
const text = @import("text.zig");
const Sorted = @import("Sorted.zig");
const Schema = @import("Snapshot.zig").Schema;
const Transition = @import("Transition.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Table = Sqlite.Table;

const meta_pending_key = "p";
const meta_id_mode_key = "i";
const meta_format_key = "v";

// Bumped whenever what's stored changes in a way older code can't read.
// 2: pending changes have a payload flag (see Op). A version 1 database is
// converted when it's opened: only its pending changes differ.
const format_version: u8 = 2;

// The pending queue is a log where several changes to the same document can be
// queued between updates. The key is the DocRef + u64 sequence, allowing changes
// to be applied in order.
const seq_len = 8;

// The key for a pending document. When IdMode == .raw, it's the big-endian u32
// id. When IdMode == .mapped, it's the u16 length + external id. The length
// keeps a key from being mistaken for the prefix of a longer one. Big-endian,
// so that sequential ids are sequential keys (appends to the B-tree).
pub const DocRef = struct {
    buf: [2 + fdb.max_key_len]u8 = undefined,
    len: usize = 0,

    pub fn fromId(id: u32) DocRef {
        var self: DocRef = .{ .len = 4 };
        std.mem.writeInt(u32, self.buf[0..4], id, .big);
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

// Always the first part of a change. replace and patch are followed by a
// PayloadFlag. A payload that's set is in the pending payload table that
// goes with the queue (payloadTable), under the same key: a pending value
// stays small, so reading the queue never reads payloads.
const Op = enum(u8) {
    delete = 0,
    // followed by the flag (none or set), then the document's FacetKeys
    replace = 1,
    // followed by the flag, a little-endian u32 byte length of the removes,
    // the removes' FacetKeys, then the adds' FacetKeys
    patch = 2,
};

const PayloadFlag = enum(u8) {
    // replace: the document has none. patch: it keeps its own.
    none = 0,
    set = 1,
    // patch only
    remove = 2,
};

// Where the payloads of a pending queue's changes are.
fn payloadTable(queue_table: Table) Table {
    return switch (queue_table) {
        .pending_a => .pending_payloads_a,
        .pending_b => .pending_payloads_b,
        else => unreachable,
    };
}

const Storage = @This();

io: Io,
allocator: Allocator,
id_mode: fdb.IdMode,
store: *Sqlite,

pending_state: u1,
pending_mutex: Io.RwLock,
pending_seq: std.atomic.Value(u64),
pending_queued: Table,
pending_upgrade: Table,

pub const Options = struct {
    id_mode: fdb.IdMode = .raw,
    sync: Sqlite.Sync = .normal,
    payload_cache_size: usize = 0,
};

pub fn init(io: Io, allocator: Allocator, path: [:0]const u8, opts: Options) !Storage {
    const store = try Sqlite.open(io, allocator, path, opts.sync, opts.payload_cache_size);
    errdefer store.close();

    var self: Storage = .{
        .io = io,
        .store = store,
        .allocator = allocator,
        .id_mode = opts.id_mode,
        .pending_mutex = .init,
        .pending_seq = .init(0),
        .pending_state = 0,
        .pending_queued = .pending_a,
        .pending_upgrade = .pending_b,
    };

    var reader = try store.reader();
    defer reader.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    if (try reader.get(.meta, meta_pending_key, allocator, &buf)) {
        if (buf.items.len == 1 and buf.items[0] == 1) {
            self.pending_state = 1;
            std.mem.swap(Table, &self.pending_queued, &self.pending_upgrade);
        }
    }

    try self.checkMeta(&reader);

    // Whatever is still pending was queued before this sequence.
    var seq: u64 = 0;
    for ([_]Table{ .pending_a, .pending_b }) |table| {
        var it = reader.iterator(table);
        defer it.deinit();
        while (try it.next()) |entry| {
            _ = try self.pendingDocRef(entry.key);
            seq = @max(seq, std.mem.readInt(u64, entry.key[entry.key.len - seq_len ..][0..seq_len], .big) + 1);
        }
    }
    self.pending_seq = .init(seq);
    return self;
}

pub fn deinit(self: *const Storage) void {
    self.store.close();
}

// The format version and the id mode are recorded when the database is
// created. Once set, the id mode can't change, so we enforce it on re-open.
fn checkMeta(self: *const Storage, reader: *Sqlite.Reader) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);

    if (try reader.get(.meta, meta_format_key, self.allocator, &buf) == false) {
        {
            var it = reader.iterator(.meta);
            defer it.deinit();
            if (try it.next() != null) {
                return error.UnsupportedFormat;
            }
        }
        // a new database
        // the batch borrows them
        const version = [_]u8{format_version};
        const id_mode = [_]u8{@backingInt(self.id_mode)};
        var batch: Sqlite.Batch = .init(self.allocator);
        defer batch.deinit();
        try batch.put(.meta, meta_format_key, &version);
        try batch.put(.meta, meta_id_mode_key, &id_mode);
        return self.store.commit(&batch);
    }
    if (buf.items.len != 1 or (buf.items[0] != 1 and buf.items[0] != format_version)) {
        return error.UnsupportedFormat;
    }
    const version = buf.items[0];

    if (try reader.get(.meta, meta_id_mode_key, self.allocator, &buf) == false or buf.items.len != 1) {
        return error.InvalidData;
    }
    if (buf.items[0] != @backingInt(self.id_mode)) {
        return error.IdModeMismatch;
    }

    if (version == 1) {
        // Last, so a database we refuse keeps its version and its queue: an
        // older version can still open it (the tables Sqlite.open adds are
        // new ones, which it ignores).
        try self.convertV1();
    }
}

// Version 1 changes have no payload flag: replace and patch get one (none),
// right after the op. In SQL, in one commit with the version: a big queue
// never goes through memory. || makes text of blobs, without changing a byte,
// and the cast makes it a blob again.
fn convertV1(self: *const Storage) !void {
    var batch: Sqlite.Batch = .init(self.allocator);
    defer batch.deinit();
    inline for (.{ "pending_a", "pending_b" }) |table| {
        try batch.exec("update " ++ table ++ " set v = cast(substr(v, 1, 1) || x'00' || substr(v, 2) as blob) where substr(v, 1, 1) != x'00'");
    }
    try batch.put(.meta, meta_format_key, &[_]u8{format_version});
    try self.store.commit(&batch);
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

// What the docs table is keyed by: the u32 id (raw) or the key (mapped).
fn docKey(self: *const Storage, ref: []const u8) []const u8 {
    return switch (self.id_mode) {
        .raw => ref,
        .mapped => ref[2..],
    };
}

pub const StoredDoc = struct {
    id: u32,
    facets: FacetKeys,
};

// A docs entry. Raw: the key is the big-endian id, the value the FacetKeys.
// Mapped: the key is the document's key, the value is its little-endian u32
// id followed by the FacetKeys.
pub fn parseDoc(self: *const Storage, key: []const u8, value: []const u8) !StoredDoc {
    switch (self.id_mode) {
        .raw => {
            if (key.len != 4) {
                return error.InvalidData;
            }
            return .{ .id = std.mem.readInt(u32, key[0..4], .big), .facets = .{ .buf = value } };
        },
        .mapped => {
            if (value.len < 4) {
                return error.InvalidData;
            }
            return .{ .id = std.mem.readInt(u32, value[0..4], .little), .facets = .{ .buf = value[4..] } };
        },
    }
}

// A null or empty payload means the document has none.
pub fn queueUpsert(self: *Storage, allocator: Allocator, doc: *const DocRef, facets: fdb.Facets, payload: ?[]const u8) !void {
    const p = upsertPayload(facets, payload);
    const data = try encodeUpsert(allocator, facets, p != null);
    defer allocator.free(data);
    return self.queue(doc, data, p);
}

pub fn queueDelete(self: *Storage, doc: *const DocRef) !void {
    return self.queue(doc, &delete_change, null);
}

// Removes are applied before adds. A null payload keeps the document's, an
// empty one removes it.
pub fn queuePatch(self: *Storage, allocator: Allocator, doc: *const DocRef, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
    const data = try encodePatch(allocator, add, remove, patchFlag(payload));
    defer allocator.free(data);
    return self.queue(doc, data, patchPayload(payload));
}

const delete_change = [_]u8{@backingInt(Op.delete)};

// What goes in the pending payload table, if anything. Not the payload of a
// document without facets: it's deleted.
fn upsertPayload(facets: fdb.Facets, payload: ?[]const u8) ?[]const u8 {
    if (facets.len == 0) {
        return null;
    }
    const p = payload orelse return null;
    return if (p.len == 0) null else p;
}

fn patchFlag(payload: ?[]const u8) PayloadFlag {
    const p = payload orelse return .none;
    return if (p.len == 0) .remove else .set;
}

fn patchPayload(payload: ?[]const u8) ?[]const u8 {
    return if (patchFlag(payload) == .set) payload else null;
}

fn encodeUpsert(allocator: Allocator, facets: fdb.Facets, has_payload: bool) ![]u8 {
    const list = facets.ptr[0..facets.len];
    var data_len: usize = 2;
    for (list) |facet| {
        data_len += facetKeyLen(facet);
    }
    const data = try allocator.alloc(u8, data_len);
    data[0] = @backingInt(Op.replace);
    data[1] = @backingInt(if (has_payload) PayloadFlag.set else PayloadFlag.none);
    var pos: usize = 2;
    for (list) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    return data;
}

fn encodePatch(allocator: Allocator, add: fdb.Facets, remove: fdb.Facets, flag: PayloadFlag) ![]u8 {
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

    const data = try allocator.alloc(u8, patch_header_len + remove_len + add_len);
    data[0] = @backingInt(Op.patch);
    data[1] = @backingInt(flag);
    std.mem.writeInt(u32, data[2..6], @intCast(remove_len), .little);
    var pos: usize = patch_header_len;
    for (removes) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    for (adds) |facet| {
        pos += writeFacetKey(data[pos..], facet);
    }
    return data;
}

// op, payload flag, removes' length
const patch_header_len = 6;

fn queue(self: *Storage, doc: *const DocRef, data: []const u8, payload: ?[]const u8) !void {
    const ref = doc.slice();
    var buf: [@sizeOf(DocRef) + seq_len]u8 = undefined;
    @memcpy(buf[0..ref.len], ref);
    const key = buf[0 .. ref.len + seq_len];

    self.pending_mutex.lockSharedUncancelable(self.io);
    defer self.pending_mutex.unlockShared(self.io);
    // Taken with the lock held, so that a change can't end up in a later
    // update than one queued after it.
    std.mem.writeInt(u64, key[ref.len..][0..seq_len], self.pending_seq.fetchAdd(1, .monotonic), .big);
    const p = payload orelse return self.store.put(self.pending_queued, key, data);

    // both or neither
    var batch: Sqlite.Batch = .init(self.allocator);
    defer batch.deinit();
    try batch.put(self.pending_queued, key, data);
    try batch.put(payloadTable(self.pending_queued), key, p);
    return self.store.commit(&batch);
}

// Changes to several documents, queued together: they end up in the same
// update, in the order they were added, and a crash keeps all or none of
// them.
pub const Changes = struct {
    storage: *Storage,
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Change) = .empty,

    const Change = struct {
        // DocRef, then room for the sequence
        key: []u8,
        ref_len: usize,
        data: []const u8,
        // for the pending payload table
        payload: ?[]const u8,
    };

    pub fn init(storage: *Storage, allocator: Allocator) Changes {
        return .{ .storage = storage, .arena = .init(allocator) };
    }

    pub fn deinit(self: *Changes) void {
        self.arena.deinit();
    }

    pub fn len(self: *const Changes) usize {
        return self.list.items.len;
    }

    pub fn upsert(self: *Changes, doc: *const DocRef, facets: fdb.Facets, payload: ?[]const u8) !void {
        const p = upsertPayload(facets, payload);
        return self.add(doc, try encodeUpsert(self.arena.allocator(), facets, p != null), p);
    }

    pub fn patch(self: *Changes, doc: *const DocRef, add_: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
        return self.add(doc, try encodePatch(self.arena.allocator(), add_, remove, patchFlag(payload)), patchPayload(payload));
    }

    pub fn delete(self: *Changes, doc: *const DocRef) !void {
        return self.add(doc, &delete_change, null);
    }

    fn add(self: *Changes, doc: *const DocRef, data: []const u8, payload: ?[]const u8) !void {
        const a = self.arena.allocator();
        const ref = doc.slice();
        const key = try a.alloc(u8, ref.len + seq_len);
        @memcpy(key[0..ref.len], ref);
        const p = if (payload) |p| try a.dupe(u8, p) else null;
        try self.list.append(a, .{ .key = key, .ref_len = ref.len, .data = data, .payload = p });
    }

    // Queues everything in one commit. On success, the list is empty again.
    pub fn commit(self: *Changes) !void {
        const changes = self.list.items;
        if (changes.len == 0) {
            return;
        }
        const storage = self.storage;

        var batch: Sqlite.Batch = .init(self.arena.child_allocator);
        defer batch.deinit();

        {
            // Held until the commit is done, so that update can't swap the
            // queues in the middle: everything goes to the same one.
            storage.pending_mutex.lockSharedUncancelable(storage.io);
            defer storage.pending_mutex.unlockShared(storage.io);

            // consecutive, in the order they were added
            var seq = storage.pending_seq.fetchAdd(changes.len, .monotonic);
            for (changes) |change| {
                std.mem.writeInt(u64, change.key[change.ref_len..][0..seq_len], seq, .big);
                seq += 1;
                try batch.put(storage.pending_queued, change.key, change.data);
                if (change.payload) |p| {
                    try batch.put(payloadTable(storage.pending_queued), change.key, p);
                }
            }
            try storage.store.commit(&batch);
        }

        self.list = .empty;
        // A batch of big payloads isn't kept for the next, smaller one.
        _ = self.arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
    }
};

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

// What an update applies. Changes queued from now on go to the other queue.
pub fn getPendingDocuments(self: *Storage, allocator: Allocator, schema: *const Schema) !PendingDocumentIterator {
    {
        var reader = try self.store.reader();
        errdefer reader.deinit();

        const unfinished = blk: {
            var it = reader.iterator(self.pending_upgrade);
            defer it.deinit();
            break :blk try it.next() != null;
        };
        if (unfinished) {
            // a previous update failed after the swap, it has to be done again
            return .init(self, allocator, schema, reader);
        }
        reader.deinit();
    }

    {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);

        const next_state = ~self.pending_state;
        try self.store.put(.meta, meta_pending_key, &[_]u8{next_state});

        std.mem.swap(Table, &self.pending_queued, &self.pending_upgrade);
        self.pending_state = next_state;
    }

    // After the swap: nothing more can be added to what it reads.
    var reader = try self.store.reader();
    errdefer reader.deinit();
    return .init(self, allocator, schema, reader);
}

// The payload of each document (null if it has none), copied with allocator.
// keys are what the documents are stored under: see payloadKey. More than
// fdb.max_result_len bytes in all is error.ResultTooLarge.
pub fn getPayloads(self: *Storage, allocator: Allocator, keys: []const []const u8, out: []?[]const u8) !void {
    return self.store.getPayloads(keys, allocator, out, fdb.max_result_len);
}

// What a payload is stored under, for a raw id. In mapped id mode, it's the
// key itself.
pub fn payloadKey(id: u32) [4]u8 {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, id, .big);
    return buf;
}

// Every committed document, see parseDoc.
pub fn getDocuments(self: *const Storage) !DocumentIterator {
    var reader = try self.store.reader();
    errdefer reader.deinit();
    return .{ .reader = reader, .it = reader.iterator(.docs) };
}

pub const DocumentIterator = struct {
    reader: Sqlite.Reader,
    it: Sqlite.Iterator,

    pub fn deinit(self: *DocumentIterator) void {
        self.it.deinit();
        self.reader.deinit();
    }

    // Valid until the next call
    pub fn next(self: *DocumentIterator) !?Sqlite.Entry {
        return self.it.next();
    }
};

// Yields one Action per document with pending changes: what it was (from
// the docs table) and what it is once every change queued for it is applied.
// A document without any facet left doesn't exist. Reads come from a
// snapshot, writes are collected in a batch that commit applies.
const PendingDocumentIterator = struct {
    storage: *Storage,
    allocator: Allocator,
    schema: *const Schema,
    reader: Sqlite.Reader,
    it: Sqlite.Iterator,
    batch: Sqlite.Batch,
    done: bool = false,
    // reader and it are open
    reading: bool = true,

    // Copies of what the current Action points to, reset on the next call to
    // next: the document's stored value and its pending changes.
    doc_arena: std.heap.ArenaAllocator,
    // The first pending entry of the next document, read while looking for
    // the end of the current one.
    peeked: ?Sqlite.Entry = null,
    peek_key: std.ArrayList(u8) = .empty,
    peek_value: std.ArrayList(u8) = .empty,
    // the document's FacetKeys, as changes are applied
    keys: std.ArrayList([]const u8) = .empty,
    // keys, encoded
    encoded: std.ArrayList(u8) = .empty,
    // what saveDocument writes, in mapped id mode
    value: std.ArrayList(u8) = .empty,
    existing: std.ArrayList(u8) = .empty,
    // What the changes do to the document's payload.
    payload: PayloadChange = .keep,
    // Nothing to remove: a database that doesn't use payloads doesn't get a
    // delete for every document an update replaces.
    no_payloads: bool,

    // Payloads aren't read: commit moves one from the pending payload table,
    // so a bulk load of big payloads isn't in memory.
    const PayloadChange = union(enum) {
        keep,
        remove,
        // the key (in the doc arena) of the pending change that set it
        set: []const u8,
    };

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

    fn init(storage: *Storage, allocator: Allocator, schema: *const Schema, reader_: Sqlite.Reader) !PendingDocumentIterator {
        var reader = reader_;
        const no_payloads = try reader.isEmpty(.payloads);
        const it = reader.iterator(storage.pending_upgrade);
        return .{
            .no_payloads = no_payloads,
            .storage = storage,
            .allocator = allocator,
            .schema = schema,
            .reader = reader,
            .it = it,
            .batch = .init(allocator),
            .doc_arena = .init(allocator),
        };
    }

    pub fn deinit(self: *PendingDocumentIterator) void {
        self.endRead();
        self.batch.deinit();
        self.doc_arena.deinit();
        self.peek_key.deinit(self.allocator);
        self.peek_value.deinit(self.allocator);
        self.keys.deinit(self.allocator);
        self.encoded.deinit(self.allocator);
        self.value.deinit(self.allocator);
        self.existing.deinit(self.allocator);
    }

    fn endRead(self: *PendingDocumentIterator) void {
        if (self.reading) {
            self.reading = false;
            self.it.deinit();
            self.reader.deinit();
        }
    }

    // Applies everything saved, deleted and finished, atomically. Nothing
    // can be read after.
    pub fn commit(self: *PendingDocumentIterator) !void {
        // While our read transaction is open, the commit's checkpoint can't
        // copy the commit itself, which then stays in the WAL.
        self.endRead();
        try self.storage.store.commit(&self.batch);
    }

    // The next pending entry, copied into the doc arena.
    fn nextEntry(self: *PendingDocumentIterator) !?Sqlite.Entry {
        const a = self.doc_arena.allocator();
        if (self.peeked) |entry| {
            self.peeked = null;
            return .{ .key = try a.dupe(u8, entry.key), .value = try a.dupe(u8, entry.value) };
        }
        const entry = try self.it.next() orelse return null;
        return .{ .key = try a.dupe(u8, entry.key), .value = try a.dupe(u8, entry.value) };
    }

    fn peek(self: *PendingDocumentIterator, entry: Sqlite.Entry) !void {
        self.peek_key.clearRetainingCapacity();
        self.peek_value.clearRetainingCapacity();
        try self.peek_key.appendSlice(self.allocator, entry.key);
        try self.peek_value.appendSlice(self.allocator, entry.value);
        self.peeked = .{ .key = self.peek_key.items, .value = self.peek_value.items };
    }

    pub fn next(self: *PendingDocumentIterator) !?Action {
        while (self.done == false) {
            _ = self.doc_arena.reset(.retain_capacity);

            const first = try self.nextEntry() orelse {
                self.done = true;
                return null;
            };
            const ref = try self.storage.pendingDocRef(first.key);
            const doc_key = self.storage.docKey(ref);

            // existing is only overwritten by the next document
            const existing: ?StoredDoc = blk: {
                if (try self.reader.get(.docs, doc_key, self.allocator, &self.existing) == false) {
                    break :blk null;
                }
                break :blk try self.storage.parseDoc(doc_key, self.existing.items);
            };

            self.keys.clearRetainingCapacity();
            if (existing) |e| {
                var facets = e.facets;
                while (try facets.next()) |key| {
                    try self.keys.append(self.allocator, key);
                }
            }

            self.payload = .keep;
            try self.apply(first);
            while (true) {
                const entry = try self.it.next() orelse {
                    self.done = true;
                    break;
                };
                if (entry.key.len != first.key.len or std.mem.startsWith(u8, entry.key, ref) == false) {
                    // the next document's, leave it for the next call
                    try self.peek(entry);
                    break;
                }
                const a = self.doc_arena.allocator();
                try self.apply(.{ .key = try a.dupe(u8, entry.key), .value = try a.dupe(u8, entry.value) });
            }
            self.encoded.clearRetainingCapacity();
            for (self.keys.items) |key| {
                var len: [2]u8 = undefined;
                std.mem.writeInt(u16, &len, @intCast(key.len), .little);
                try self.encoded.appendSlice(self.allocator, &len);
                try self.encoded.appendSlice(self.allocator, key);
            }
            const new_facets: FacetKeys = .{ .buf = self.encoded.items };

            // Written here, not by the caller: the payload can change when the
            // facets don't.
            if (existing != null or new_facets.buf.len != 0) {
                try self.savePayload(doc_key);
            }

            if (existing) |e| {
                if (new_facets.buf.len == 0) {
                    return .{ .delete = .{ .key = doc_key, .id = e.id, .old_facets = e.facets } };
                }
                return .{ .update = .{ .key = doc_key, .id = e.id, .new_facets = new_facets, .old_facets = e.facets } };
            }
            if (new_facets.buf.len != 0) {
                const id: ?u32 = switch (self.storage.id_mode) {
                    .raw => std.mem.readInt(u32, doc_key[0..4], .big),
                    .mapped => null,
                };
                return .{ .insert = .{ .key = doc_key, .id = id, .new_facets = new_facets } };
            }
            // didn't exist and still doesn't
        }
        return null;
    }

    fn savePayload(self: *PendingDocumentIterator, doc_key: []const u8) !void {
        // the keys are only valid until the next call to next
        switch (self.payload) {
            .keep => {},
            .remove => if (self.no_payloads == false) {
                try self.batch.delete(.payloads, try self.batch.dupe(doc_key));
            },
            .set => |from| try self.batch.movePayload(
                try self.batch.dupe(doc_key),
                payloadTable(self.storage.pending_upgrade),
                try self.batch.dupe(from),
            ),
        }
    }

    // applies a change (a pending entry, in the doc arena) to keys and
    // payload
    fn apply(self: *PendingDocumentIterator, entry: Sqlite.Entry) !void {
        const value = entry.value;
        if (value.len == 0) {
            return error.InvalidData;
        }

        const keys = &self.keys;
        const op = std.enums.fromInt(Op, value[0]) orelse return error.InvalidData;
        if (op == .delete) {
            keys.clearRetainingCapacity();
        } else {
            if (value.len < 2) {
                return error.InvalidData;
            }
            const flag = std.enums.fromInt(PayloadFlag, value[1]) orelse return error.InvalidData;
            switch (op) {
                .delete => unreachable,
                .replace => {
                    keys.clearRetainingCapacity();
                    var facets: FacetKeys = .{ .buf = value[2..] };
                    while (try facets.next()) |key| {
                        try keys.append(self.allocator, key);
                    }
                    self.payload = switch (flag) {
                        .none => .remove,
                        .set => .{ .set = entry.key },
                        .remove => return error.InvalidData,
                    };
                },
                .patch => {
                    if (value.len < patch_header_len) {
                        return error.InvalidData;
                    }
                    const remove_len = std.mem.readInt(u32, value[2..6], .little);
                    if (value.len - patch_header_len < remove_len) {
                        return error.InvalidData;
                    }
                    var removes: FacetKeys = .{ .buf = value[patch_header_len..][0..remove_len] };
                    while (try removes.next()) |key| {
                        try self.removeFacet(key);
                    }
                    var adds: FacetKeys = .{ .buf = value[patch_header_len + remove_len ..] };
                    while (try adds.next()) |key| {
                        try self.addFacet(key);
                    }
                    switch (flag) {
                        .none => {},
                        .set => self.payload = .{ .set = entry.key },
                        .remove => self.payload = .remove,
                    }
                },
            }
        }
        if (keys.items.len == 0) {
            // A document without facets doesn't exist, and its payload goes
            // with it: a later change that brings it back starts without one.
            self.payload = .remove;
        }
    }

    // An empty value removes every value of the facet.
    fn removeFacet(self: *PendingDocumentIterator, key: []const u8) !void {
        const name, const value = try splitKey(key);
        self.removeMatching(name, if (value.len == 0) null else value);
    }

    // A sort field or a text field has one value, which an add replaces.
    // Otherwise, adding a value the document already has does nothing.
    fn addFacet(self: *PendingDocumentIterator, key: []const u8) !void {
        const name, const value = try splitKey(key);
        if (self.schema.sortField(name) != null or self.schema.textField(name) != null) {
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
    pub fn deleteDocument(self: *PendingDocumentIterator, key: []const u8) !void {
        // key is only valid until the next call to next
        try self.batch.delete(.docs, try self.batch.dupe(key));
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
        // both are only valid until the next call to next
        try self.batch.put(.docs, try self.batch.dupe(key), try self.batch.dupe(value));
    }

    // Everything pending was applied. The queue is cleared first, since the
    // batch has its own copy of everything it writes: the documents then
    // reuse its pages, and a bulk load doesn't leave the file twice its size
    // (half of it free pages). Its payloads are read by the batch: they're
    // moved one at a time, and the rest (superseded ones) cleared last.
    pub fn finish(self: *PendingDocumentIterator) !void {
        try self.batch.clearFirst(self.storage.pending_upgrade);
        try self.batch.clear(payloadTable(self.storage.pending_upgrade));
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
    //
    // Only diffing two versions of a document needs its keys sorted and
    // without duplicates (see Transition.Doc). Sorting is most of the cost of
    // expanding, so documents that are only added or removed skip it.
    pub fn expand(self: FacetKeys, allocator: Allocator, out: *Expanded, schema: *const Schema, order: Order) !void {
        const sep = schema.hierarchy_sep;
        out.keys.clearRetainingCapacity();
        out.scratch.clearRetainingCapacity();

        try out.values.resize(allocator, schema.sort_fields.len);
        @memset(out.values.items, Sorted.missing);
        try out.texts.resize(allocator, schema.text_fields.len);
        @memset(out.texts.items, "");
        out.text.clearRetainingCapacity();

        // Keys with empty segments are rebuilt in scratch. They're never longer
        // than the raw key.
        try out.scratch.ensureTotalCapacity(allocator, self.buf.len);

        var it: FacetKeys = .{ .buf = self.buf };
        while (try it.next()) |key| {
            // our name:value separator is 0, we use ':' in documentation because
            // it's easier.
            const name_end = std.mem.indexOfScalar(u8, key, 0) orelse return error.InvalidData;
            const value = key[name_end + 1 ..];
            if (name_end == 0 and schema.reservesEmptyName()) {
                // A document stored without text fields (or before the empty
                // name was reserved) can have it. Indexed, it would pass for
                // one of the text index's trigrams.
                continue;
            }

            if (schema.sort_fields.len != 0) {
                if (schema.sortField(key[0..name_end])) |field| {
                    out.values.items[field] = Sorted.parse(value);
                    continue;
                }
            }
            if (schema.text_fields.len != 0) {
                if (schema.textField(key[0..name_end])) |field| {
                    out.texts.items[field] = value;
                    continue;
                }
            }

            // Without an empty segment, which is almost always, every key is a
            // prefix of the raw key: they're found in one pass, and dropped
            // if it turns out there's an empty one.
            const mark = out.keys.items.len;
            if (try prefixKeys(allocator, &out.keys, key, name_end + 1, sep)) {
                continue;
            }
            out.keys.shrinkRetainingCapacity(mark);

            var segments = std.mem.tokenizeScalar(u8, value, sep);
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

        if (schema.text_fields.len != 0) {
            // The trigram keys are in their own buffer, which can't move once
            // the keys point into it.
            try text.encode(allocator, &out.analyzer, out.texts.items, &out.text);
            out.trigrams.clearRetainingCapacity();
            try text.trigramKeys(allocator, out.text.items, &out.trigrams);
            var i: usize = 0;
            while (i < out.trigrams.items.len) : (i += 4) {
                try out.keys.append(allocator, out.trigrams.items[i..][0..4]);
            }
        }

        const keys = out.keys.items;
        if (keys.len == 0 or order == .any) {
            return;
        }

        // sorted keys makes diffing easier
        std.mem.sortUnstable([]const u8, keys, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return bytes.lessThan(a, b);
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

    pub const Order = enum {
        // sorted, without duplicates
        sorted,
        // as they come, possibly with duplicates
        any,
    };

    // Appends key's prefixes that end at a separator, then key, if no segment
    // of its value (key[start..]) is empty. False, with only some of them
    // appended, if one is.
    fn prefixKeys(allocator: Allocator, keys: *std.ArrayList([]const u8), key: []const u8, start: usize, sep: u8) !bool {
        var segment = start;
        while (std.mem.indexOfScalarPos(u8, key, segment, sep)) |pos| {
            if (pos == segment) {
                return false;
            }
            try keys.append(allocator, key[0..pos]);
            segment = pos + 1;
        }
        if (segment == key.len) {
            return false;
        }
        try keys.append(allocator, key);
        return true;
    }

    // The keys are slices into the FacetKeys' buf and scratch. Reuse it
    // across calls to expand.
    pub const Expanded = struct {
        keys: std.ArrayList([]const u8) = .empty,
        scratch: std.ArrayList(u8) = .empty,
        // one per sort field
        values: std.ArrayList(f64) = .empty,
        // one per text field, and what they're analyzed into
        texts: std.ArrayList([]const u8) = .empty,
        text: std.ArrayList(u8) = .empty,
        trigrams: std.ArrayList(u8) = .empty,
        analyzer: text.Analyzer = .{},

        pub fn deinit(self: *Expanded, allocator: Allocator) void {
            self.keys.deinit(allocator);
            self.scratch.deinit(allocator);
            self.values.deinit(allocator);
            self.texts.deinit(allocator);
            self.text.deinit(allocator);
            self.trigrams.deinit(allocator);
            self.analyzer.deinit(allocator);
        }

        pub fn doc(self: *const Expanded) Transition.Doc {
            return .{ .keys = self.keys.items, .values = self.values.items, .text = self.text.items };
        }
    };
};
