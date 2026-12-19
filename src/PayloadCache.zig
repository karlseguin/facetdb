// Recently read payloads, in front of SQLite's payloads table (see
// Sqlite.getPayloads). It's byte-limited: each shard evicts entries to stay
// under its share of the limit. A document without a payload is cached too
// (as null).
//
// Concurrency: a shard has a RwLock. get takes it shared, only to find the
// entry and take a reference, and copies the payload after unlocking. put,
// invalidate and clear take it exclusively, and allocate and free outside it.
// An entry is freed when its last reference goes: the cache holds one while
// the entry is in the shard, and each get one while it copies. So an evicted
// or invalidated entry can outlive its removal, by at most a copy (the shard
// can briefly be over its limit by that much).
//
// Eviction is CLOCK (second chance), since get can't move an entry under a
// shared lock: get marks it referenced, and eviction moves a referenced entry
// from the back of the list to the front, unmarked, instead of evicting it.
//
// Staleness: a commit that changes payloads runs between startWrite and
// endWrite, and invalidates each key it writes in between, after SQLite has
// committed. `epoch` is odd from startWrite to endWrite. A reader takes the
// epoch before its lookups (begin) and only puts what it read from SQLite back
// if the epoch is still the same then, checked under the shard's lock:
//
//   - if the commit started (the epoch is odd, or newer) after the reader took
//     its epoch, put does nothing: what it read may be from before or after
//     the commit.
//   - if not, the reader's SQLite snapshot (taken after begin) is from before
//     the commit, and so is what it puts. The commit's invalidation comes
//     later, under the same lock, and removes it.
//
// So nothing older than the last commit stays cached. A reader that needs
// every payload from the same commit checks that the epoch didn't change
// (unchanged): if it did, some of its hits may predate a commit that its
// SQLite reads saw.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const List = std.DoublyLinkedList;

const PayloadCache = @This();

io: Io,
shards: []Shard,
// Must be thread-safe: whichever thread drops an entry's last reference
// frees it.
allocator: Allocator,
// Bigger entries aren't cached: they'd evict too much of their shard.
max_entry: usize,
epoch: std.atomic.Value(u64) = .init(0),

// limit is in bytes, at least 1 (0 is no cache: the caller doesn't make one).
// Small limits get fewer shards, so each can still hold a few entries.
pub fn init(io: Io, allocator: Allocator, limit: usize) !*PayloadCache {
    std.debug.assert(limit > 0);
    const self = try allocator.create(PayloadCache);
    errdefer allocator.destroy(self);

    const count: usize = std.math.clamp(limit / (1024 * 1024), 1, 16);
    const shards = try allocator.alloc(Shard, count);
    const per_shard = @max(1, limit / count);
    for (shards) |*shard| {
        shard.* = .{ .limit = per_shard };
    }

    self.* = .{
        .io = io,
        .shards = shards,
        .allocator = allocator,
        .max_entry = per_shard / 4,
    };
    return self;
}

// No get may be running.
pub fn deinit(self: *PayloadCache) void {
    for (self.shards) |*shard| {
        shard.map.deinit(self.allocator);
        while (shard.list.popFirst()) |node| {
            const entry: *Entry = @fieldParentPtr("node", node);
            std.debug.assert(entry.refs.load(.monotonic) == 1);
            self.destroyEntry(entry);
        }
    }
    self.allocator.free(self.shards);
    self.allocator.destroy(self);
}

// The epoch to pass to get, put and unchanged. Odd while a commit that
// changes payloads runs: get and put then do nothing.
pub fn begin(self: *const PayloadCache) u64 {
    return self.epoch.load(.seq_cst);
}

// No commit changed payloads since begin returned epoch.
pub fn unchanged(self: *const PayloadCache, epoch: u64) bool {
    return epoch & 1 == 0 and self.epoch.load(.seq_cst) == epoch;
}

// True if key is cached: out is then a copy of its payload (made with
// allocator), or null if it has none.
pub fn get(self: *PayloadCache, epoch: u64, key: []const u8, allocator: Allocator, out: *?[]const u8) !bool {
    if (epoch & 1 == 1) {
        return false;
    }
    const entry = self.acquire(key) orelse return false;
    defer self.release(entry);
    out.* = if (entry.value()) |v| try allocator.dupe(u8, v) else null;
    return true;
}

// Caches what was read from SQLite after begin returned epoch, unless a
// commit started since. It's best effort: running out of memory only means
// it isn't cached.
pub fn put(self: *PayloadCache, epoch: u64, key: []const u8, value: ?[]const u8) void {
    if (epoch & 1 == 1) {
        return;
    }
    const value_len = if (value) |v| v.len else 0;
    // no_value can't be a length
    if (key.len + value_len + entry_overhead > self.max_entry or value_len >= no_value) {
        return;
    }

    const hash = hashKey(key);
    const entry = self.createEntry(key, value) catch return;
    var evicted: List = .{};
    const shard = self.shardFor(hash);
    shard.lock.lockUncancelable(self.io);
    const added = self.add(shard, epoch, hash, entry, &evicted);
    shard.lock.unlock(self.io);

    if (!added) {
        // never shared
        self.destroyEntry(entry);
    }
    self.releaseAll(&evicted);
}

// Before SQLite commits a change to payloads. Only one write at a time
// (Sqlite's writer_mutex).
pub fn startWrite(self: *PayloadCache) void {
    const prev = self.epoch.fetchAdd(1, .seq_cst);
    std.debug.assert(prev & 1 == 0);
}

// After the commit (or its rollback), once every key it wrote is invalidated.
pub fn endWrite(self: *PayloadCache) void {
    const prev = self.epoch.fetchAdd(1, .seq_cst);
    std.debug.assert(prev & 1 == 1);
}

// Between startWrite and endWrite.
pub fn invalidate(self: *PayloadCache, key: []const u8) void {
    const hash = hashKey(key);
    const shard = self.shardFor(hash);
    shard.lock.lockUncancelable(self.io);
    const kv = shard.map.fetchRemoveAdapted(key, Adapter{ .key_hash = hash });
    if (kv) |removed| {
        shard.list.remove(&removed.key.node);
        shard.bytes -= removed.key.cost();
    }
    shard.lock.unlock(self.io);

    if (kv) |removed| {
        self.release(removed.key);
    }
}

// Between startWrite and endWrite.
pub fn clear(self: *PayloadCache) void {
    for (self.shards) |*shard| {
        shard.lock.lockUncancelable(self.io);
        var removed = shard.list;
        shard.list = .{};
        shard.map.clearRetainingCapacity();
        shard.bytes = 0;
        shard.lock.unlock(self.io);

        self.releaseAll(&removed);
    }
}

// The cached entry for key, with a reference the caller releases.
fn acquire(self: *PayloadCache, key: []const u8) ?*Entry {
    const hash = hashKey(key);
    const shard = self.shardFor(hash);
    shard.lock.lockSharedUncancelable(self.io);
    defer shard.lock.unlockShared(self.io);

    const entry = shard.map.getKeyAdapted(key, Adapter{ .key_hash = hash }) orelse return null;
    // Neither can race a free: removing the entry takes the lock exclusively,
    // and until then the cache's reference keeps it alive.
    _ = entry.refs.fetchAdd(1, .monotonic);
    entry.referenced.store(true, .monotonic);
    return entry;
}

fn release(self: *PayloadCache, entry: *Entry) void {
    // acq_rel: every other holder's reads of the entry happen before the
    // free.
    if (entry.refs.fetchSub(1, .acq_rel) == 1) {
        self.destroyEntry(entry);
    }
}

fn releaseAll(self: *PayloadCache, list: *List) void {
    while (list.popFirst()) |node| {
        self.release(@fieldParentPtr("node", node));
    }
}

// Under the shard's exclusive lock. Adds entry unless a commit started since
// epoch or key is already cached, and moves what that evicts to evicted.
fn add(self: *PayloadCache, shard: *Shard, epoch: u64, hash: u64, entry: *Entry, evicted: *List) bool {
    if (self.epoch.load(.seq_cst) != epoch) {
        // Under the lock: see the top of the file.
        return false;
    }
    const gop = shard.map.getOrPutAdapted(self.allocator, entry.key(), Adapter{ .key_hash = hash }) catch return false;
    if (gop.found_existing) {
        // Another reader of the same epoch got there first, with the same
        // payload.
        return false;
    }
    gop.key_ptr.* = entry;
    shard.list.prepend(&entry.node);
    shard.bytes += entry.cost();

    // Each pass clears every mark it meets, and nothing marks under the
    // exclusive lock, so this ends. entry, at the front, is never evicted:
    // it's at most a quarter of the limit.
    while (shard.bytes > shard.limit) {
        const node = shard.list.popLast().?;
        const old: *Entry = @fieldParentPtr("node", node);
        if (old.referenced.load(.monotonic)) {
            old.referenced.store(false, .monotonic);
            shard.list.prepend(node);
            continue;
        }
        const removed = shard.map.remove(old);
        std.debug.assert(removed);
        shard.bytes -= old.cost();
        evicted.append(node);
    }
    return true;
}

fn hashKey(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}

// The map uses the hash's low bits for the bucket and its top 7 bits as a
// fingerprint, so the shard comes from neither: keys of one shard would
// otherwise share them. Bits 24..55 leave the map 2^24 buckets of its own.
fn shardFor(self: *PayloadCache, hash: u64) *Shard {
    const mid: u32 = @truncate(hash >> 24);
    return &self.shards[(@as(u64, mid) * self.shards.len) >> 32];
}

// The Entry, then its key, then its value: one allocation.
fn createEntry(self: *PayloadCache, key: []const u8, value: ?[]const u8) !*Entry {
    const v = value orelse "";
    const mem = try self.allocator.alignedAlloc(u8, .of(Entry), @sizeOf(Entry) + key.len + v.len);
    const entry: *Entry = @ptrCast(mem.ptr);
    entry.* = .{
        .key_len = @intCast(key.len),
        .value_len = if (value != null) @intCast(v.len) else no_value,
    };
    @memcpy(entry.data()[0..key.len], key);
    @memcpy(entry.data()[key.len..][0..v.len], v);
    return entry;
}

fn destroyEntry(self: *PayloadCache, entry: *Entry) void {
    const mem: [*]align(@alignOf(Entry)) u8 = @ptrCast(entry);
    self.allocator.free(mem[0 .. @sizeOf(Entry) + entry.dataLen()]);
}

// What an entry costs besides its key and value: the Entry, its map slot and
// the allocators' rounding, roughly.
const entry_overhead = 64;

// value_len of a document with no payload
const no_value = std.math.maxInt(u32);

const Shard = struct {
    limit: usize,
    bytes: usize = 0,
    lock: Io.RwLock = .init,
    // Newest at the front. Eviction takes from the back (see the top of the
    // file).
    list: List = .{},
    map: std.HashMapUnmanaged(*Entry, void, Context, std.hash_map.default_max_load_percentage) = .empty,
};

// The map's own hashing, when it grows. Lookups use Adapter.
const Context = struct {
    pub fn hash(_: Context, entry: *Entry) u64 {
        return hashKey(entry.key());
    }

    pub fn eql(_: Context, a: *Entry, b: *Entry) bool {
        return a == b;
    }
};

// Looks up a key with the hash shardFor already used.
const Adapter = struct {
    key_hash: u64,

    pub fn hash(self: Adapter, _: []const u8) u64 {
        return self.key_hash;
    }

    pub fn eql(_: Adapter, key: []const u8, entry: *Entry) bool {
        return std.mem.eql(u8, key, entry.key());
    }
};

// Followed by its key and value. Only refs and referenced change once it's in
// a shard.
const Entry = struct {
    node: List.Node = .{},
    // The cache's (while the entry is in a shard) and each get's.
    refs: std.atomic.Value(u32) = .init(1),
    key_len: u32,
    // no_value for a document with no payload
    value_len: u32,
    // A get read it since eviction last passed it.
    referenced: std.atomic.Value(bool) = .init(false),

    fn data(self: *Entry) [*]u8 {
        return @ptrCast(@as([*]Entry, @ptrCast(self)) + 1);
    }

    fn dataLen(self: *const Entry) usize {
        return self.key_len + if (self.value_len == no_value) 0 else self.value_len;
    }

    fn key(self: *const Entry) []const u8 {
        return @constCast(self).data()[0..self.key_len];
    }

    fn value(self: *const Entry) ?[]const u8 {
        if (self.value_len == no_value) {
            return null;
        }
        return @constCast(self).data()[self.key_len..][0..self.value_len];
    }

    fn cost(self: *const Entry) usize {
        return self.dataLen() + entry_overhead;
    }
};

comptime {
    std.debug.assert(@sizeOf(Entry) == 32);
}

const testing = @import("testing.zig");

test "PayloadCache: get, put, evict" {
    const io = testing.io;
    const cache = try init(io, testing.allocator, 1000);
    defer cache.deinit();
    // one shard of 1000 bytes, entries up to 250
    try testing.expectEqual(1, cache.shards.len);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var e = cache.begin();
    var out: ?[]const u8 = undefined;
    try testing.expectEqual(true, try cache.get(e, "a", a, &out) == false);
    cache.put(e, "a", "one");
    cache.put(e, "b", null);
    try testing.expectEqual(true, try cache.get(e, "a", a, &out));
    try testing.expectEqual("one", out.?);
    try testing.expectEqual(true, try cache.get(e, "b", a, &out));
    try testing.expectEqual(null, out);

    // too big
    cache.put(e, "big", &@as([200]u8, @splat('x')));
    try testing.expectEqual(true, try cache.get(e, "big", a, &out) == false);

    // a costs 68, b 65, and each of these 66: the last one overflows by 57.
    // a and b, at the back, were read, so they get a second chance and "c",
    // which wasn't, goes instead.
    var keys: [14][1]u8 = undefined;
    for (&keys, 0..) |*k, i| {
        k.* = .{'c' + @as(u8, @intCast(i))};
        cache.put(e, k, "v");
    }
    try testing.expectEqual(true, try cache.get(e, "c", a, &out) == false);
    try testing.expectEqual(true, try cache.get(e, "a", a, &out));
    try testing.expectEqual(true, try cache.get(e, "b", a, &out));
    try testing.expectEqual(68 + 65 + 13 * 66, cache.shards[0].bytes);

    // a write invalidates, and a reader from before it can't put back
    const before = cache.begin();
    cache.startWrite();
    try testing.expectEqual(true, try cache.get(cache.begin(), "a", a, &out) == false);
    cache.invalidate("a");
    cache.endWrite();
    cache.put(before, "a", "stale");
    e = cache.begin();
    try testing.expectEqual(true, cache.unchanged(before) == false);
    try testing.expectEqual(true, cache.unchanged(e));
    try testing.expectEqual(true, try cache.get(e, "a", a, &out) == false);

    cache.startWrite();
    cache.clear();
    cache.endWrite();
    try testing.expectEqual(0, cache.shards[0].bytes);
    try testing.expectEqual(0, cache.shards[0].map.count());
}

test "PayloadCache: a removed entry lives until its last reader is done" {
    const io = testing.io;
    const cache = try init(io, testing.allocator, 1000);
    defer cache.deinit();

    const e = cache.begin();
    cache.put(e, "a", "one");
    cache.put(e, "b", "two");

    // as get does, before copying
    const held_a = cache.acquire("a").?;
    const held_b = cache.acquire("b").?;
    try testing.expectEqual(2, held_a.refs.load(.monotonic));

    cache.startWrite();
    cache.invalidate("a");
    cache.clear();
    cache.endWrite();
    try testing.expectEqual(true, cache.acquire("a") == null);

    // still readable: the testing allocator would catch a use after free or
    // a leak
    try testing.expectEqual("one", held_a.value().?);
    try testing.expectEqual("two", held_b.value().?);
    cache.release(held_a);
    cache.release(held_b);
}
