// Where documents and pending changes are stored. Storage only needs a
// key-value store from it:
//
//   - four tables (docs, meta and the two pending queues), each a
//     `(k blob primary key, v blob) without rowid`
//   - single autocommitted puts, from any thread (queueing a change)
//   - a consistent read view: point gets and ordered iteration of a table
//   - an atomic batch of puts, deletes and table clears (an update)
//
// WAL mode: the reader's transaction is a snapshot that doesn't block (or get
// blocked by) the writer. The read view and the batch are separate so that
// the write lock is only held while a batch commits, not while an update is
// worked out.
const std = @import("std");
const c = @import("sqlite_c");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Sqlite = @This();

pub const Table = enum(u2) {
    docs,
    meta,
    pending_a,
    pending_b,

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

// Only 1 reader, with no mutex. The caller has to make sure it's only used by
// one thread at a time. It's used at startup (single thread), and by Builder
// which has its own mutex to make sure only one is run at a time.
reader_conn: *c.sqlite3,
reading: std.atomic.Value(bool) = .init(false),
get_stmts: [Table.count]*c.sqlite3_stmt,
iter_stmts: [Table.count]*c.sqlite3_stmt,

// path is the database file, created if missing
pub fn open(io: Io, allocator: Allocator, path: [:0]const u8, sync: Sync) !*Sqlite {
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
    };

    self.writer_conn = try connect(path, sync);
    errdefer _ = c.sqlite3_close_v2(self.writer_conn);
    for (std.enums.values(Table)) |table| {
        var buf: [128]u8 = undefined;
        try exec(self.writer_conn, try std.fmt.bufPrintSentinel(&buf, "create table if not exists {t} (k blob primary key, v blob not null) without rowid", .{table}, 0));
    }

    // Statements are finalized by sqlite3_close_v2.
    for (std.enums.values(Table), 0..) |table, i| {
        var buf: [128]u8 = undefined;
        self.put_stmts[i] = try prepare(self.writer_conn, try std.fmt.bufPrint(&buf, "insert or replace into {t} (k, v) values (?1, ?2)", .{table}));
        self.delete_stmts[i] = try prepare(self.writer_conn, try std.fmt.bufPrint(&buf, "delete from {t} where k = ?1", .{table}));
        self.clear_stmts[i] = try prepare(self.writer_conn, try std.fmt.bufPrint(&buf, "delete from {t}", .{table}));
    }

    self.reader_conn = try connect(path, sync);
    errdefer _ = c.sqlite3_close_v2(self.reader_conn);
    for (std.enums.values(Table), 0..) |table, i| {
        var buf: [128]u8 = undefined;
        self.get_stmts[i] = try prepare(self.reader_conn, try std.fmt.bufPrint(&buf, "select v from {t} where k = ?1", .{table}));
        self.iter_stmts[i] = try prepare(self.reader_conn, try std.fmt.bufPrint(&buf, "select k, v from {t} order by k", .{table}));
    }
    return self;
}

fn connect(path: [:0]const u8, sync: Sync) !*c.sqlite3 {
    var conn_: ?*c.sqlite3 = null;
    // NOMUTEX: each connection is used by one thread at a time (writer under
    // the mutex, reader_conn by the one Reader)
    const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX;
    const rc = c.sqlite3_open_v2(path.ptr, &conn_, flags, null);
    const conn = conn_ orelse return error.StorageMemory;
    errdefer _ = c.sqlite3_close_v2(conn);
    try check(rc);
    try exec(conn, "pragma journal_mode = wal");
    // In WAL mode, NORMAL only fsyncs at checkpoints. (OFF never does, and an
    // OS crash can then corrupt the database.)
    try exec(conn, if (sync == .normal) "pragma synchronous = normal" else "pragma synchronous = full");
    // Checkpoints are where NORMAL fsyncs. The default (every 1000 pages, ~4MB
    // of WAL) makes single queued changes pay for one far too often.
    try exec(conn, "pragma wal_autocheckpoint = 8192");
    // A big update grows the WAL past that, and SQLite keeps the file at its
    // largest unless told otherwise: truncate it back after a checkpoint.
    try exec(conn, "pragma journal_size_limit = 67108864");
    try check(c.sqlite3_busy_timeout(conn, 10_000));
    return conn;
}

pub fn close(self: *Sqlite) void {
    _ = c.sqlite3_close_v2(self.reader_conn);
    _ = c.sqlite3_close_v2(self.writer_conn);
    self.allocator.destroy(self);
}

// A single autocommitted write. Safe to call from any thread.
pub fn put(self: *Sqlite, table: Table, key: []const u8, value: []const u8) !void {
    self.writer_mutex.lockUncancelable(self.io);
    defer self.writer_mutex.unlock(self.io);
    try run(self.put_stmts[@backingInt(table)], key, value);
}

// Applies the whole batch atomically, in order.
pub fn commit(self: *Sqlite, batch: *const Batch) !void {
    self.writer_mutex.lockUncancelable(self.io);
    defer self.writer_mutex.unlock(self.io);

    try exec(self.writer_conn, "begin immediate");
    errdefer exec(self.writer_conn, "rollback") catch {};
    for (batch.ops.items) |op| {
        const i = @backingInt(op.table);
        switch (op.kind) {
            .put => try run(self.put_stmts[i], op.key, op.value),
            .delete => try run(self.delete_stmts[i], op.key, null),
            .clear => try run(self.clear_stmts[i], null, null),
        }
    }
    try exec(self.writer_conn, "commit");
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
        value: []const u8 = "",
    };

    pub const Kind = enum {
        put,
        delete,
        // removes every entry of the table
        clear,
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

    pub fn clear(self: *Batch, table: Table) !void {
        try self.ops.append(self.arena.allocator(), .{ .table = table, .kind = .clear });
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
