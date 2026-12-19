// Where documents and pending changes are stored. Storage only needs a
// key-value store from it:
//
//   - seven tables (docs, meta, the two pending queues, payloads, and the
//     pending queues' payloads), each a `(k blob primary key, v blob)`:
//     without rowid, except the payload ones
//   - single autocommitted puts, from any thread (queueing a change)
//   - a consistent read view: point gets and ordered iteration of a table
//   - an atomic batch of puts, deletes, table clears and payload copies (an
//     update)
//   - consistent payload gets from any thread (queries), on a bounded pool of
//     connections
//
// WAL mode: the reader's transaction is a snapshot that doesn't block (or get
// blocked by) the writer. The read view and the batch are separate so that
// the write lock is only held while a batch commits, not while an update is
// worked out.
const std = @import("std");
const c = @import("sqlite_c");

const PayloadCache = @import("PayloadCache.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Sqlite = @This();

pub const Table = enum(u3) {
    docs,
    meta,
    pending_a,
    pending_b,
    // A document's payload, keyed like docs
    payloads,
    // the payloads of pending_a's and pending_b's changes
    pending_payloads_a,
    pending_payloads_b,

    const count = std.enums.values(Table).len;
};

pub const Sync = enum(u8) {
    // DB is never corrupted, but an OS crash can lose data.
    normal = 0,
    // Every commit is fsync'd: nothing committed is ever lost.
    full = 1,
};

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

io: Io,
allocator: Allocator,

// Every write goes through this connection, and guarded by writer_mutex
writer_conn: *c.sqlite3,
writer_mutex: Io.Mutex = .init,
put_stmts: [Table.count]*c.sqlite3_stmt,
delete_stmts: [Table.count]*c.sqlite3_stmt,
clear_stmts: [Table.count]*c.sqlite3_stmt,
// into payloads, from each table (see Batch.movePayload)
copy_stmts: [Table.count]*c.sqlite3_stmt,

// Only 1 reader, with no mutex. The caller has to make sure it's only used by
// one thread at a time. It's used at startup (single thread), and by Builder
// which has its own mutex to make sure only one is run at a time.
reader_conn: *c.sqlite3,
reading: std.atomic.Value(bool) = .init(false),
get_stmts: [Table.count]*c.sqlite3_stmt,
iter_stmts: [Table.count]*c.sqlite3_stmt,
empty_stmts: [Table.count]*c.sqlite3_stmt,

// Idle connections for getPayloads, which queries use concurrently. One is
// opened when none is idle, up to max_conns: past that, a query waits for one
// (slots has a permit per connection that could be taken). A connection is
// only held during getPayloads, so they're all idle when the database is
// closed.
pool_mutex: Io.Mutex = .init,
pool: std.ArrayList(*PoolConn) = .empty,
pool_slots: Io.Semaphore = .{ .permits = max_conns },
// The absolute path SQLite resolved when opening: the pool opens connections
// later, possibly after the process changed directory.
path: [:0]const u8,
sync: Sync,
// null when the cache size is 0
cache: ?*PayloadCache,

const max_conns = 32;

const PoolConn = struct {
    conn: *c.sqlite3,
    get_stmt: *c.sqlite3_stmt,
};

// path is the database file, created if missing. cache_size is the payload
// cache's limit, in bytes (0 for none).
pub fn open(io: Io, allocator: Allocator, path: [:0]const u8, sync: Sync, cache_size: usize) !*Sqlite {
    const self = try allocator.create(Sqlite);
    errdefer allocator.destroy(self);
    self.* = .{
        .io = io,
        .allocator = allocator,
        .writer_conn = undefined,
        .put_stmts = undefined,
        .delete_stmts = undefined,
        .clear_stmts = undefined,
        .reader_conn = undefined,
        .get_stmts = undefined,
        .iter_stmts = undefined,
        .empty_stmts = undefined,
        .copy_stmts = undefined,
        .path = undefined,
        .sync = sync,
        .cache = null,
    };

    // pool connections can always be given back
    try self.pool.ensureTotalCapacity(allocator, max_conns);
    errdefer self.pool.deinit(allocator);

    if (cache_size != 0) {
        self.cache = try PayloadCache.init(io, allocator, cache_size);
    }
    errdefer if (self.cache) |cache| cache.deinit();

    self.writer_conn = try connect(path, sync, true);
    errdefer closeConn(self.writer_conn);
    _ = c.sqlite3_wal_hook(self.writer_conn, walHook, null);

    const resolved: [*c]const u8 = c.sqlite3_db_filename(self.writer_conn, "main");
    if (resolved == null) {
        return error.StorageCantOpen;
    }
    self.path = try allocator.dupeSentinel(u8, std.mem.span(resolved), 0);
    errdefer allocator.free(self.path);

    for (std.enums.values(Table)) |table| {
        var buf: [128]u8 = undefined;
        // Payloads are big rows, which WITHOUT ROWID handles badly: each keeps
        // about 1KB in the tree, so it gets deep. With ~4KB payloads, reads
        // were 3x faster with a rowid (and ~10% slower with ~300B ones).
        const rowid = table == .payloads or table == .pending_payloads_a or table == .pending_payloads_b;
        try exec(self.writer_conn, tableSql(&buf, "create table if not exists {t} (k blob primary key, v blob not null){s}", .{ table, if (rowid) "" else " without rowid" }));
    }

    for (std.enums.values(Table), 0..) |table, i| {
        var buf: [128]u8 = undefined;
        self.put_stmts[i] = try prepare(self.writer_conn, tableSql(&buf, "insert or replace into {t} (k, v) values (?1, ?2)", .{table}));
        self.delete_stmts[i] = try prepare(self.writer_conn, tableSql(&buf, "delete from {t} where k = ?1", .{table}));
        self.clear_stmts[i] = try prepare(self.writer_conn, tableSql(&buf, "delete from {t}", .{table}));
        self.copy_stmts[i] = try prepare(self.writer_conn, tableSql(&buf, "insert or replace into payloads (k, v) select ?1, v from {t} where k = ?2", .{table}));
    }

    self.reader_conn = try connect(self.path, sync, false);
    errdefer closeConn(self.reader_conn);
    self.get_stmts = try prepareGets(self.reader_conn);
    for (std.enums.values(Table), 0..) |table, i| {
        var buf: [128]u8 = undefined;
        self.iter_stmts[i] = try prepare(self.reader_conn, tableSql(&buf, "select k, v from {t} order by k", .{table}));
        // without reading a value, which can be a 16MB payload
        self.empty_stmts[i] = try prepare(self.reader_conn, tableSql(&buf, "select 1 from {t} limit 1", .{table}));
    }

    // One pool connection now, rather than in the first query that returns
    // payloads: opening it costs more than most queries do.
    self.pool.appendAssumeCapacity(try self.openPoolConn());
    return self;
}

// Formats a statement about one of our tables. The longest is under 100
// bytes, so a 128 byte buffer can't overflow.
fn tableSql(buf: *[128]u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch unreachable;
}

fn prepareGets(conn: *c.sqlite3) ![Table.count]*c.sqlite3_stmt {
    var stmts: [Table.count]*c.sqlite3_stmt = undefined;
    for (std.enums.values(Table), 0..) |table, i| {
        var buf: [128]u8 = undefined;
        stmts[i] = try prepare(conn, tableSql(&buf, "select v from {t} where k = ?1", .{table}));
    }
    return stmts;
}

// Only the first connection creates the file: the others must find it.
fn connect(path: [:0]const u8, sync: Sync, create: bool) !*c.sqlite3 {
    var conn_: ?*c.sqlite3 = null;
    // NOMUTEX: each connection is used by one thread at a time (writer under
    // the mutex, reader_conn by the one Reader, a pool connection by the
    // getPayloads that took it)
    var flags: c_int = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX;
    if (create) {
        flags |= c.SQLITE_OPEN_CREATE;
    }
    const rc = c.sqlite3_open_v2(path.ptr, &conn_, flags, null);
    const conn = conn_ orelse return error.StorageMemory;
    errdefer closeConn(conn);
    try check(rc);
    // First: pool connections open while the writer commits or checkpoints,
    // and a pragma that finds the database busy must wait, not fail.
    try check(c.sqlite3_busy_timeout(conn, 10_000));
    try exec(conn, "pragma journal_mode = wal");
    // In WAL mode, NORMAL only fsyncs at checkpoints. (OFF never does, and an
    // OS crash can then corrupt the database.)
    try exec(conn, if (sync == .normal) "pragma synchronous = normal" else "pragma synchronous = full");
    // A big update grows the WAL past that, and SQLite keeps the file at its
    // largest unless told otherwise: truncate it back after a checkpoint.
    // (The writer truncates it entirely after a big commit: see walHook.)
    try exec(conn, "pragma journal_size_limit = 67108864");
    return conn;
}

// Replaces the writer's autocheckpoint (the same threshold), called after
// each commit with the WAL's size in pages. Past journal_size_limit, the WAL
// is checkpointed and truncated now: otherwise a bulk load leaves a WAL as
// big as itself until the next write, and then 64MB of it (which, on a tmpfs,
// is RAM). Waiting for readers is fine: an update's own read transaction is
// over by then, and the pool's only last for one query.
fn walHook(_: ?*anyopaque, conn: ?*c.sqlite3, db: [*c]const u8, pages: c_int) callconv(.c) c_int {
    if (pages < wal_checkpoint_pages) {
        return c.SQLITE_OK;
    }
    const mode = if (pages > wal_truncate_pages) c.SQLITE_CHECKPOINT_TRUNCATE else c.SQLITE_CHECKPOINT_PASSIVE;
    // Like the autocheckpoint, a checkpoint that can't finish isn't an error:
    // the next commit tries again.
    _ = c.sqlite3_wal_checkpoint_v2(conn, db, mode, null, null);
    return c.SQLITE_OK;
}

// Checkpoints are where NORMAL fsyncs. SQLite's default (every 1000 pages,
// ~4MB of WAL) makes single queued changes pay for one far too often.
const wal_checkpoint_pages = 8192;
// journal_size_limit, in (4KB) pages
const wal_truncate_pages = 16384;

// sqlite3_close_v2 doesn't finalize statements: with any left, the
// connection lives on as a zombie, file and cache included. Finalizing all of
// them (not just the ones we kept) also covers a prepare that failed partway.
fn closeConn(conn: *c.sqlite3) void {
    while (c.sqlite3_next_stmt(conn, null)) |stmt| {
        _ = c.sqlite3_finalize(stmt);
    }
    _ = c.sqlite3_close_v2(conn);
}

pub fn close(self: *Sqlite) void {
    for (self.pool.items) |pc| {
        closeConn(pc.conn);
        self.allocator.destroy(pc);
    }
    self.pool.deinit(self.allocator);
    if (self.cache) |cache| cache.deinit();
    closeConn(self.reader_conn);
    closeConn(self.writer_conn);
    self.allocator.free(self.path);
    self.allocator.destroy(self);
}

// Looks up each key's payload, all as of the same commit. out[i] is a copy of
// keys[i]'s (made with allocator), or null if it has none. More than
// max_total bytes in all is error.ResultTooLarge. Safe to call from any
// thread: each call uses its own connection, and the cache has its own locks.
pub fn getPayloads(self: *Sqlite, keys: []const []const u8, allocator: Allocator, out: []?[]const u8, max_total: usize) !void {
    std.debug.assert(keys.len == out.len);
    if (keys.len == 0) {
        return;
    }
    @memset(out, null);
    var total: usize = 0;

    // Before any SQLite read: see PayloadCache.
    const cache = self.cache;
    const epoch = if (cache) |cc| cc.begin() else 0;
    // Cached keys are done, the others are read below.
    const cached = try allocator.alloc(bool, keys.len);
    defer allocator.free(cached);
    @memset(cached, false);
    var misses = keys.len;
    if (cache) |cc| {
        for (keys, out, cached) |key, *o, *hit| {
            hit.* = try cc.get(epoch, key, allocator, o);
            if (hit.*) {
                misses -= 1;
                total += if (o.*) |p| p.len else 0;
                if (total > max_total) {
                    freeAll(allocator, out);
                    return error.ResultTooLarge;
                }
            }
        }
        if (misses == 0 and cc.unchanged(epoch)) {
            return;
        }
    }
    errdefer freeAll(allocator, out);

    const pc = try self.acquireConn();
    defer self.releaseConn(pc);

    try exec(pc.conn, "begin");
    // releaseConn drops the connection if this fails
    defer exec(pc.conn, "rollback") catch {};

    for (keys, out, cached) |key, *o, hit| {
        if (hit == false) {
            o.* = try readPayload(pc.get_stmt, key, allocator, &total, max_total);
            if (cache) |cc| cc.put(epoch, key, o.*);
        }
    }
    // A commit changed payloads since the hits were found: they may be older
    // than what was just read, so they're read again (in the same
    // transaction).
    const cache_ = cache orelse return;
    if (misses == keys.len or cache_.unchanged(epoch)) {
        return;
    }
    for (keys, out, cached) |key, *o, hit| {
        if (hit) {
            if (o.*) |p| {
                total -= p.len;
                allocator.free(p);
            }
            o.* = null;
            o.* = try readPayload(pc.get_stmt, key, allocator, &total, max_total);
        }
    }
}

// key's payload (a copy), adding its length to total.
fn readPayload(stmt: *c.sqlite3_stmt, key: []const u8, allocator: Allocator, total: *usize, max_total: usize) !?[]const u8 {
    defer _ = c.sqlite3_reset(stmt);
    try bind(stmt, 1, key);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_DONE => null,
        c.SQLITE_ROW => {
            const value = column(stmt, 0);
            total.* += value.len;
            if (total.* > max_total) {
                return error.ResultTooLarge;
            }
            return try allocator.dupe(u8, value);
        },
        else => |rc| return checkErr(rc),
    };
}

fn freeAll(allocator: Allocator, payloads: []?[]const u8) void {
    for (payloads) |*p| {
        if (p.*) |bytes| allocator.free(bytes);
        p.* = null;
    }
}

// Waits when max_conns are taken.
fn acquireConn(self: *Sqlite) !*PoolConn {
    self.pool_slots.waitUncancelable(self.io);
    errdefer self.pool_slots.post(self.io);
    {
        self.pool_mutex.lockUncancelable(self.io);
        defer self.pool_mutex.unlock(self.io);
        if (self.pool.pop()) |pc| {
            return pc;
        }
    }

    return self.openPoolConn();
}

fn openPoolConn(self: *Sqlite) !*PoolConn {
    const pc = try self.allocator.create(PoolConn);
    errdefer self.allocator.destroy(pc);
    const conn = try connect(self.path, self.sync, false);
    errdefer closeConn(conn);
    pc.* = .{ .conn = conn, .get_stmt = try prepare(conn, "select v from payloads where k = ?1") };
    return pc;
}

fn releaseConn(self: *Sqlite, pc: *PoolConn) void {
    // after it's back, for whoever waits for it
    defer self.pool_slots.post(self.io);

    // Still in a transaction (the rollback failed): every later begin on it
    // would fail, so it's closed instead.
    if (c.sqlite3_get_autocommit(pc.conn) == 0) {
        closeConn(pc.conn);
        self.allocator.destroy(pc);
        return;
    }
    self.pool_mutex.lockUncancelable(self.io);
    defer self.pool_mutex.unlock(self.io);
    // open reserved room for max_conns
    self.pool.appendAssumeCapacity(pc);
}

// A single autocommitted write. Safe to call from any thread.
pub fn put(self: *Sqlite, table: Table, key: []const u8, value: []const u8) !void {
    self.writer_mutex.lockUncancelable(self.io);
    defer self.writer_mutex.unlock(self.io);
    const cache = if (table == .payloads) self.cache else null;
    if (cache) |cc| cc.startWrite();
    // after SQLite commits: see PayloadCache
    defer if (cache) |cc| {
        cc.invalidate(key);
        cc.endWrite();
    };
    try run(self.put_stmts[@backingInt(table)], key, value);
}

// Applies the whole batch atomically, in order.
pub fn commit(self: *Sqlite, batch: *const Batch) !void {
    self.writer_mutex.lockUncancelable(self.io);
    defer self.writer_mutex.unlock(self.io);

    // Queueing changes doesn't touch payloads, and leaves the cache alone.
    const cache = if (batch.changesPayloads()) self.cache else null;
    if (cache) |cc| cc.startWrite();
    // After SQLite commits (or rolls back), so that a reader can't put back
    // what it read before: see PayloadCache.
    defer if (cache) |cc| {
        invalidate(cc, batch);
        cc.endWrite();
    };

    try exec(self.writer_conn, "begin immediate");
    errdefer exec(self.writer_conn, "rollback") catch {};
    for (batch.ops.items) |op| {
        const i = @backingInt(op.table);
        switch (op.kind) {
            .put => try run(self.put_stmts[i], op.key, op.value),
            .delete => try run(self.delete_stmts[i], op.key, null),
            .clear => try run(self.clear_stmts[i], null, null),
            .sql => try exec(self.writer_conn, op.sql),
            .move_payload => {
                const from = @backingInt(op.from);
                {
                    const stmt = self.copy_stmts[from];
                    defer _ = c.sqlite3_reset(stmt);
                    try bind(stmt, 1, op.key);
                    try bind(stmt, 2, op.value);
                    const rc = c.sqlite3_step(stmt);
                    if (rc != c.SQLITE_DONE) {
                        return checkErr(rc);
                    }
                    // the source has to be there
                    if (c.sqlite3_changes(self.writer_conn) != 1) {
                        return error.InvalidData;
                    }
                }
                // Now, not when the table is cleared: the next payload reuses
                // its pages, rather than the file growing by all of them.
                try run(self.delete_stmts[from], op.value, null);
            },
        }
    }
    try exec(self.writer_conn, "commit");
}

// Removes what the batch changes from the cache.
fn invalidate(cache: *PayloadCache, batch: *const Batch) void {
    for (batch.ops.items) |op| {
        // Arbitrary SQL could do anything.
        if ((op.kind == .clear and op.table == .payloads) or op.kind == .sql) {
            cache.clear();
            return;
        }
    }
    for (batch.ops.items) |op| {
        if (op.table == .payloads) {
            cache.invalidate(op.key);
        }
    }
}

// A consistent view: every read sees the database as it was at the first
// one. Only one can exist at a time, and it's used by one thread at a time.
pub fn reader(self: *Sqlite) !Reader {
    std.debug.assert(self.reading.swap(true, .acquire) == false);
    errdefer self.reading.store(false, .release);
    try exec(self.reader_conn, "begin");
    return .{ .sqlite = self };
}

pub const Reader = struct {
    sqlite: *Sqlite,

    pub fn deinit(self: *Reader) void {
        exec(self.sqlite.reader_conn, "rollback") catch {};
        self.sqlite.reading.store(false, .release);
    }

    // Copies the value into out (replacing what it had). False if missing.
    pub fn get(self: *Reader, table: Table, key: []const u8, allocator: Allocator, out: *std.ArrayList(u8)) !bool {
        const stmt = self.sqlite.get_stmts[@backingInt(table)];
        defer _ = c.sqlite3_reset(stmt);
        try bind(stmt, 1, key);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => return false,
            c.SQLITE_ROW => {
                out.clearRetainingCapacity();
                try out.appendSlice(allocator, column(stmt, 0));
                return true;
            },
            else => |rc| return checkErr(rc),
        }
    }

    pub fn isEmpty(self: *Reader, table: Table) !bool {
        const stmt = self.sqlite.empty_stmts[@backingInt(table)];
        defer _ = c.sqlite3_reset(stmt);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => true,
            c.SQLITE_ROW => false,
            else => |rc| checkErr(rc),
        };
    }

    pub fn iterator(self: *Reader, table: Table) Iterator {
        const stmt = self.sqlite.iter_stmts[@backingInt(table)];
        _ = c.sqlite3_reset(stmt);
        return .{ .stmt = stmt };
    }
};

pub const Iterator = struct {
    stmt: *c.sqlite3_stmt,

    pub fn deinit(self: *Iterator) void {
        _ = c.sqlite3_reset(self.stmt);
    }

    // The entry is valid until the next call to next (or deinit).
    pub fn next(self: *Iterator) !?Entry {
        switch (c.sqlite3_step(self.stmt)) {
            c.SQLITE_DONE => return null,
            c.SQLITE_ROW => return .{ .key = column(self.stmt, 0), .value = column(self.stmt, 1) },
            else => |rc| return checkErr(rc),
        }
    }
};

// Writes to apply atomically. Keys and values are borrowed: they must stay
// valid until commit (dupe copies one into the batch's arena when they
// wouldn't).
pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    ops: std.ArrayList(Op) = .empty,

    pub const Op = struct {
        table: Table,
        kind: Kind,
        key: []const u8 = "",
        // move_payload: the key of the value to move
        value: []const u8 = "",
        // move_payload: the table it's in
        from: Table = .docs,
        sql: [:0]const u8 = "",
    };

    pub const Kind = enum {
        put,
        delete,
        // removes every entry of the table
        clear,
        // puts another table's value in payloads, and deletes it there
        move_payload,
        // a statement of its own (table is ignored)
        sql,
    };

    pub fn init(allocator: Allocator) Batch {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
    }

    pub fn put(self: *Batch, table: Table, key: []const u8, value: []const u8) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = table, .kind = .put, .key = key, .value = value });
    }

    pub fn delete(self: *Batch, table: Table, key: []const u8) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = table, .kind = .delete, .key = key });
    }

    // A copy that lives as long as the batch.
    pub fn dupe(self: *Batch, bytes: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, bytes);
    }

    // Puts the value of `from_key` (in `from`) as `key`'s payload, and
    // deletes it from `from`. It's read when the batch commits, so a big
    // payload is never held in memory: the source must still be there then.
    pub fn movePayload(self: *Batch, key: []const u8, from: Table, from_key: []const u8) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = .payloads, .kind = .move_payload, .key = key, .value = from_key, .from = from });
    }

    // Runs sql (which must outlive the batch) as part of the batch: for a
    // change too big to go through memory.
    pub fn exec(self: *Batch, sql: [:0]const u8) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = .meta, .kind = .sql, .sql = sql });
    }

    // Whether committing it can change what getPayloads returns.
    fn changesPayloads(self: *const Batch) bool {
        for (self.ops.items) |op| {
            if (op.table == .payloads or op.kind == .sql) {
                return true;
            }
        }
        return false;
    }

    pub fn clear(self: *Batch, table: Table) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = table, .kind = .clear });
    }

    // Clears the table before any other op of the batch, which then reuses
    // the pages that frees instead of growing the file. Nothing in the batch
    // may read the table.
    pub fn clearFirst(self: *Batch, table: Table) !void {
        try self.ops.insert(self.arena.allocator(), 0, .{ .table = table, .kind = .clear });
    }
};

// Binds key and value (when not null) as ?1 and ?2 and steps to completion.
fn run(stmt: *c.sqlite3_stmt, key: ?[]const u8, value: ?[]const u8) !void {
    defer _ = c.sqlite3_reset(stmt);
    if (key) |k| try bind(stmt, 1, k);
    if (value) |v| try bind(stmt, 2, v);
    const rc = c.sqlite3_step(stmt);
    if (rc != c.SQLITE_DONE) {
        return checkErr(rc);
    }
}

fn bind(stmt: *c.sqlite3_stmt, index: c_int, bytes: []const u8) !void {
    // static: the bytes outlive the step. A null pointer would bind NULL,
    // so an empty blob gets a non-null one.
    const ptr: *const anyopaque = if (bytes.len == 0) @ptrCast("") else @ptrCast(bytes.ptr);
    try check(c.sqlite3_bind_blob(stmt, index, ptr, @intCast(bytes.len), null));
}

fn column(stmt: *c.sqlite3_stmt, index: c_int) []const u8 {
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
    if (len == 0) return "";
    const ptr: [*]const u8 = @ptrCast(c.sqlite3_column_blob(stmt, index));
    return ptr[0..len];
}

fn prepare(conn: *c.sqlite3, sql: []const u8) !*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    try check(c.sqlite3_prepare_v3(conn, sql.ptr, @intCast(sql.len), c.SQLITE_PREPARE_PERSISTENT, &stmt, null));
    return stmt.?;
}

fn exec(conn: *c.sqlite3, sql: [:0]const u8) !void {
    try check(c.sqlite3_exec(conn, sql.ptr, null, null, null));
}

fn check(rc: c_int) !void {
    if (rc == c.SQLITE_OK) return;
    return checkErr(rc);
}

fn checkErr(rc: c_int) error{ StorageLocked, StorageMemory, StorageIO, StorageCorrupted, StorageFull, StorageCantOpen, StorageNotADatabase, StorageUnknown } {
    return switch (rc & 0xff) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED => error.StorageLocked,
        c.SQLITE_NOMEM => error.StorageMemory,
        c.SQLITE_IOERR => error.StorageIO,
        c.SQLITE_CORRUPT => error.StorageCorrupted,
        c.SQLITE_FULL => error.StorageFull,
        c.SQLITE_CANTOPEN => error.StorageCantOpen,
        c.SQLITE_NOTADB => error.StorageNotADatabase,
        else => error.StorageUnknown,
    };
}
