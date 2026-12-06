const std = @import("std");

const paged = @import("paged.zig");
const text = @import("text.zig");
const tuning = @import("tuning.zig");
pub const Set = @import("Set.zig").Set;
pub const Sorted = @import("Sorted.zig");

const Allocator = std.mem.Allocator;

// One immutable generation of all indexes. A query acquires the current
// snapshot once, and all other operations done against that snapshot, with no
// locking needed. It contains:
//   slots: slot id => set + children (in pages)
//   names: set name => slot id (in shards)
//   forward: doc id => slot ids (in chunks)
//   sorts: doc id => value (in pages), and doc ids ordered by value (in leaves)
//   keys: doc id => the document's key (in pages, mapped id mode only)
//   texts: doc id => the document's analyzed text (in pages, see text.zig)
//   labels: the words of the facet values text searches (see text.zig)
const Snapshot = @This();

// On its own cache line, every query writes to it.
ref: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),

generation: u64 align(std.atomic.cache_line) = 0,
pool: *Pool,

// Every document
all: *const Set,
names: NameMap = .{},
slots: Slots = .{},
// Every slot id is less than this
slot_len: u32 = 0,
forward: Forward = .{},
// One per Schema.sort_fields
sorts: []const Sorted = &.{},
// Mapped id mode only (empty otherwise)
keys: Keys = .{},
// Every doc id with a key is less than this
doc_len: u32 = 0,
// Config.text_fields only (empty otherwise)
texts: Texts = .{},
labels: ?*const text.Labels = null,

// Set when the next generation is published. This snapshot holds a reference
// to the next one, so that generations are reclaimed in order
next: ?*Snapshot = null,
// What this generation (and possibly earlier ones) uses and the next doesn't
garbage: paged.Garbage = .{},

// Used by the pool while this isn't a snapshot
pool_next: ?*Snapshot = null,

pub const none = std.math.maxInt(u32);

pub const Schema = struct {
    hierarchy_sep: u8 = 0,
    isolated: []const []const u8 = &.{},
    sort_fields: []const []const u8 = &.{},
    text_fields: []const []const u8 = &.{},
    text_categories: []const []const u8 = &.{},
    text_attributes: []const []const u8 = &.{},

    pub fn textField(self: *const Schema, name: []const u8) ?usize {
        for (self.text_fields, 0..) |field, i| {
            if (std.mem.eql(u8, field, name)) {
                return i;
            }
        }
        return null;
    }

    // Is it a facet whose values are text labels?
    pub fn isLabelFacet(self: *const Schema, name: []const u8) bool {
        for ([_][]const []const u8{ self.text_categories, self.text_attributes }) |names| {
            for (names) |n| {
                if (std.mem.eql(u8, n, name)) return true;
            }
        }
        return false;
    }

    pub fn sortField(self: *const Schema, name: []const u8) ?usize {
        for (self.sort_fields, 0..) |field, i| {
            if (std.mem.eql(u8, field, name)) {
                return i;
            }
        }
        return null;
    }

    // With text fields, the empty name is the text index's facet: its
    // values are trigrams. Without them, it's a facet like any other.
    pub fn reservesEmptyName(self: *const Schema) bool {
        return self.text_fields.len != 0;
    }

    // The text index's trigrams (see reservesEmptyName) always are.
    pub fn isIsolated(self: *const Schema, name: []const u8) bool {
        if (name.len == 0 and self.reservesEmptyName()) {
            return true;
        }
        for (self.isolated) |pattern| {
            if (matches(pattern, name)) {
                return true;
            }
        }
        return false;
    }

    // key is a set's ("name\x00value"). The text index's trigrams (see
    // reservesEmptyName) always are.
    pub fn isIsolatedKey(self: *const Schema, key: []const u8) bool {
        if (key.len != 0 and key[0] == 0 and self.reservesEmptyName()) {
            return true;
        }
        if (self.isolated.len == 0) {
            return false;
        }
        const name_end = std.mem.indexOfScalar(u8, key, 0) orelse key.len;
        return self.isIsolated(key[0..name_end]);
    }

    fn matches(pattern: []const u8, name: []const u8) bool {
        if (pattern[pattern.len - 1] == '*') {
            return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
        }
        return std.mem.eql(u8, pattern, name);
    }

    // Not empty, and '*' only at the end.
    pub fn validPattern(pattern: []const u8) bool {
        if (pattern.len == 0) {
            return false;
        }
        return std.mem.indexOfScalar(u8, pattern[0 .. pattern.len - 1], '*') == null;
    }
};

const Slot = struct {
    set: ?*const Set = null,
    // Sorted by name
    children: ?*const Children = null,
};

pub const Slots = paged.Paged(Slot, tuning.slot_page_bits, .{});
pub const Keys = paged.Paged(?*const DocKey, tuning.key_page_bits, null);
pub const Texts = paged.Paged(?*const DocKey, tuning.key_page_bits, null);

// The slot id of a set ("facet\x00value") or of a facet ("facet")
pub fn find(self: *const Snapshot, name: []const u8) ?u32 {
    return self.names.get(self.slots, name);
}

pub fn get(self: *const Snapshot, name: []const u8) ?*const Set {
    const id = self.find(name) orelse return null;
    return self.slots.get(id).set;
}

// id must be a live slot
pub fn set(self: *const Snapshot, id: u32) *const Set {
    return self.slots.get(id).set.?;
}

// Slot ids of the direct children of a slot, sorted by name.
pub fn children(self: *const Snapshot, id: u32) []const u32 {
    const list = self.slots.get(id).children orelse return &.{};
    return list.ids();
}

// The key of a document (mapped id mode).
pub fn docKey(self: *const Snapshot, doc: u32) ?[]const u8 {
    const key = self.keys.get(doc) orelse return null;
    return key.bytes();
}

// The document's analyzed text (see text.Words), "" if it has none.
pub fn docText(self: *const Snapshot, doc: u32) []const u8 {
    const t = self.texts.get(doc) orelse return "";
    return t.bytes();
}

pub fn docCount(self: *const Snapshot) u32 {
    return self.all.count;
}

// Fails if the snapshot was already reclaimed, in which case it's no longer
// the current one.
fn tryAcquire(self: *Snapshot) bool {
    var ref = self.ref.load(.monotonic);
    while (ref != 0) {
        ref = self.ref.cmpxchgWeak(ref, ref + 1, .acquire, .monotonic) orelse return true;
    }
    return false;
}

pub fn release(self: *Snapshot) void {
    var snapshot = self;
    while (true) {
        if (snapshot.ref.fetchSub(1, .acq_rel) != 1) {
            return;
        }
        // Only the last generation has no next (and that one will be destroyed
        // by the Database)
        const next = snapshot.next.?;
        snapshot.garbage.free(snapshot.pool.allocator);
        snapshot.pool.put(snapshot);
        snapshot = next;
    }
}

// Frees everything this generation references (when nothing else references it)
pub fn destroy(self: *Snapshot) void {
    const allocator = self.pool.allocator;
    std.debug.assert(self.next == null);
    std.debug.assert(self.ref.load(.acquire) <= 1);

    var id: usize = 0;
    while (id < self.slot_len) : (id += 1) {
        const slot = self.slots.get(id);
        if (slot.set) |s| {
            s.destroy(allocator);
        }
        if (slot.children) |list| {
            list.destroy(allocator);
        }
    }
    self.slots.destroy(allocator);

    for (self.names.shards) |maybe_shard| {
        if (maybe_shard) |shard| {
            shard.destroy(allocator);
        }
    }
    allocator.free(self.names.shards);

    for (self.forward.pages.pages) |maybe_page| {
        const page = maybe_page orelse continue;
        for (page) |maybe_chunk| {
            if (maybe_chunk) |chunk| {
                chunk.destroy(allocator);
            }
        }
    }
    self.forward.pages.destroy(allocator);

    for (self.sorts) |*sorted| {
        sorted.destroy(allocator);
    }
    allocator.free(self.sorts);

    for (self.keys.pages) |maybe_page| {
        const page = maybe_page orelse continue;
        for (page) |maybe_key| {
            if (maybe_key) |key| {
                key.destroy(allocator);
            }
        }
    }
    self.keys.destroy(allocator);

    for (self.texts.pages) |maybe_page| {
        const page = maybe_page orelse continue;
        for (page) |maybe_text| {
            if (maybe_text) |t| {
                t.destroy(allocator);
            }
        }
    }
    self.texts.destroy(allocator);
    if (self.labels) |labels| {
        labels.destroy(allocator);
    }

    self.all.destroy(allocator);
    self.ref.store(0, .release);
    self.pool.put(self);
}

// The generation that queries use.
pub const Current = struct {
    ptr: std.atomic.Value(*Snapshot),

    pub fn init(snapshot: *Snapshot) Current {
        return .{ .ptr = .init(snapshot) };
    }

    // Without acquiring it. Only used in specific cases when the caller knows
    // it cannot be replaced
    pub fn get(self: *const Current) *Snapshot {
        return self.ptr.load(.acquire);
    }

    pub fn acquire(self: *const Current) *Snapshot {
        while (true) {
            const snapshot = self.ptr.load(.acquire);
            if (snapshot.tryAcquire()) {
                return snapshot;
            } else {
                // the snapshot was replaced inbetween the load and the acquire
                // get the new one
            }
        }
    }

    pub fn publish(self: *Current, next: *Snapshot) void {
        const old = self.ptr.load(.acquire);
        // ours, and the old generation's (see Snapshot.next)
        next.ref.store(2, .release);
        old.next = next;
        self.ptr.store(next, .release);
        old.release();
    }
};

// Generation 0: no documents.
pub fn initEmpty(pool: *Pool, schema: *const Schema) !*Snapshot {
    const allocator = pool.allocator;

    const all = try Set.init(allocator, "", &.{});
    errdefer all.destroy(allocator);

    const sorts = try allocator.alloc(Sorted, schema.sort_fields.len);
    errdefer allocator.free(sorts);
    @memset(sorts, .{});

    const self = try pool.get();
    self.* = .{
        .pool = pool,
        .all = all,
        .sorts = sorts,
    };
    self.ref.store(1, .release);
    return self;
}

// Snapshot headers are never freed while the database is open, only reused.
// Because of this, it is always safe to tryAcquire on one.
pub const Pool = struct {
    allocator: Allocator,
    // Every header (only touched by the builder)
    headers: std.ArrayList(*Snapshot) = .empty,
    // Headers that can be reused (Any thread can push, only the builder pops)
    free: std.atomic.Value(?*Snapshot) = .init(null),

    pub fn deinit(self: *Pool) void {
        for (self.headers.items) |header| {
            self.allocator.destroy(header);
        }
        self.headers.deinit(self.allocator);
    }

    pub fn get(self: *Pool) !*Snapshot {
        var head = self.free.load(.acquire);
        while (head) |h| {
            // No ABA: nothing else pops, so h stays in the list (and its
            // pool_next stays put) until we remove it.
            head = self.free.cmpxchgWeak(h, h.pool_next, .acq_rel, .acquire) orelse return h;
        }

        try self.headers.ensureUnusedCapacity(self.allocator, 1);
        const header = try self.allocator.create(Snapshot);
        header.ref = .init(0); // must stay 0 until the snapshot is complete
        self.headers.appendAssumeCapacity(header);
        return header;
    }

    // ref must be 0
    pub fn put(self: *Pool, header: *Snapshot) void {
        var head = self.free.load(.acquire);
        while (true) {
            header.pool_next = head;
            head = self.free.cmpxchgWeak(head, header, .acq_rel, .acquire) orelse return;
        }
    }
};

// Sorted (by name) slot ids. A single allocation: the ids follow the header.
pub const Children = extern struct {
    len: u32,

    pub fn create(allocator: Allocator, list: []const u32) !*Children {
        const buf = try allocator.alignedAlloc(u8, .of(Children), size(list.len));
        const self: *Children = @ptrCast(buf.ptr);
        self.len = @intCast(list.len);
        @memcpy(@constCast(self.ids()), list);
        return self;
    }

    pub fn destroy(self: *const Children, allocator: Allocator) void {
        const ptr: [*]align(@alignOf(Children)) const u8 = @ptrCast(self);
        allocator.free(ptr[0..size(self.len)]);
    }

    pub fn ids(self: *const Children) []const u32 {
        const ptr: [*]const u32 = @ptrCast(self);
        return ptr[1..][0..self.len];
    }

    fn size(len: usize) usize {
        return @sizeOf(u32) * (1 + len);
    }
};

// A document's key, or its analyzed text. A single allocation: the bytes
// follow the header.
pub const DocKey = extern struct {
    len: u32,

    pub fn create(allocator: Allocator, key: []const u8) !*DocKey {
        const buf = try allocator.alignedAlloc(u8, .of(DocKey), @sizeOf(DocKey) + key.len);
        const self: *DocKey = @ptrCast(buf.ptr);
        self.len = @intCast(key.len);
        @memcpy(buf[@sizeOf(DocKey)..], key);
        return self;
    }

    pub fn destroy(self: *const DocKey, allocator: Allocator) void {
        const ptr: [*]align(@alignOf(DocKey)) const u8 = @ptrCast(self);
        allocator.free(ptr[0 .. @sizeOf(DocKey) + self.len]);
    }

    pub fn bytes(self: *const DocKey) []const u8 {
        const ptr: [*]const u8 = @ptrCast(self);
        return ptr[@sizeOf(DocKey)..][0..self.len];
    }
};

// name => slot id. The name is store din the set. We split these into shards
// (by the low bits of the hash) so that an update only has to rebuilds the
// shard(s) it changes.
pub const NameMap = struct {
    count: u32 = 0,
    // len is 0 or a power of 2
    shards: []const ?*const Shard = &.{},

    pub const Entry = extern struct {
        hash: u32,
        id: u32,
    };

    pub fn hash(name: []const u8) u32 {
        return @truncate(std.hash.Wyhash.hash(0, name));
    }

    pub fn get(self: NameMap, slots: Slots, name: []const u8) ?u32 {
        if (self.shards.len == 0) {
            return null;
        }
        const h = hash(name);
        const shard = self.shards[h & (self.shards.len - 1)] orelse return null;
        const entries = shard.entries();
        const mask = entries.len - 1;
        var i = shard.home(h);
        while (true) : (i = (i + 1) & mask) {
            const entry = entries[i];
            if (entry.id == none) {
                return null;
            }
            if (entry.hash == h and std.mem.eql(u8, slots.get(entry.id).set.?.name(), name)) {
                return entry.id;
            }
        }
    }

    // An open-addressing (linear probing) table that's never more than half
    // full. A single allocation: the entries follow the header.
    pub const Shard = extern struct {
        // capacity is 1 << bits
        bits: u32,
        count: u32,

        // list is copied
        pub fn create(allocator: Allocator, list: []const Entry) !*Shard {
            var bits: u5 = 2;
            while ((@as(usize, 1) << bits) < list.len * 2) {
                bits += 1;
            }
            const buf = try allocator.alignedAlloc(u8, .of(Shard), size(bits));
            const self: *Shard = @ptrCast(buf.ptr);
            self.* = .{ .bits = bits, .count = @intCast(list.len) };

            const table = @constCast(self.entries());
            @memset(table, .{ .hash = 0, .id = none });
            const mask = table.len - 1;
            for (list) |entry| {
                var i = self.home(entry.hash);
                while (table[i].id != none) {
                    i = (i + 1) & mask;
                }
                table[i] = entry;
            }
            return self;
        }

        pub fn destroy(self: *const Shard, allocator: Allocator) void {
            const ptr: [*]align(@alignOf(Shard)) const u8 = @ptrCast(self);
            allocator.free(ptr[0..size(@intCast(self.bits))]);
        }

        pub fn entries(self: *const Shard) []const Entry {
            const ptr: [*]const Entry = @ptrCast(self);
            return ptr[1..][0..(@as(usize, 1) << @intCast(self.bits))];
        }

        // The shard is picked by the hash's low bits, the position within it
        // by its high bits.
        fn home(self: *const Shard, h: u32) usize {
            return h >> @intCast(32 - self.bits);
        }

        fn size(bits: u5) usize {
            return @sizeOf(Entry) * (1 + (@as(usize, 1) << bits));
        }

        comptime {
            std.debug.assert(@sizeOf(Shard) == @sizeOf(Entry));
        }
    };
};

// doc id => the slot ids of every set the document is in.
pub const Forward = struct {
    pub const chunk_bits = tuning.forward_chunk_bits;
    pub const chunk_len: usize = 1 << chunk_bits;
    pub const Pages = paged.Paged(?*const Chunk, tuning.forward_page_bits, null);

    pages: Pages = .{},
    // The number of slot ids stored
    postings: u64 = 0,

    pub fn chunk(self: Forward, index: usize) ?*const Chunk {
        return self.pages.get(index);
    }

    pub fn get(self: Forward, doc: u32) []const u32 {
        const ch = self.chunk(doc >> chunk_bits) orelse return &.{};
        return ch.get(doc & (chunk_len - 1));
    }

    // The slot ids of chunk_len consecutive documents. A single allocation:
    // the ids follow the offsets.
    pub const Chunk = extern struct {
        // document i's ids are ids[offsets[i]..offsets[i + 1]]
        offsets: [chunk_len + 1]u32,

        pub fn create(allocator: Allocator, id_count: usize) !*Chunk {
            const buf = try allocator.alignedAlloc(u8, .of(Chunk), size(id_count));
            const self: *Chunk = @ptrCast(buf.ptr);
            // the last offset is what gives the allocation its size
            self.offsets[chunk_len] = @intCast(id_count);
            return self;
        }

        pub fn destroy(self: *const Chunk, allocator: Allocator) void {
            const ptr: [*]align(@alignOf(Chunk)) const u8 = @ptrCast(self);
            allocator.free(ptr[0..size(self.offsets[chunk_len])]);
        }

        pub fn ids(self: *const Chunk) []const u32 {
            const ptr: [*]const u32 = @ptrCast(self);
            return ptr[chunk_len + 1 ..][0..self.offsets[chunk_len]];
        }

        pub fn get(self: *const Chunk, i: usize) []const u32 {
            return self.ids()[self.offsets[i]..self.offsets[i + 1]];
        }

        fn size(id_count: usize) usize {
            return @sizeOf(u32) * (chunk_len + 1 + id_count);
        }
    };
};
