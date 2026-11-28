const std = @import("std");
const fdb = @import("facetdb");
pub const c = @import("roaring_c");

const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const IteratorOpts = struct {
    prefix: []const u8 = "",
    sort: bool = false,
};

// A refcounted set of document ids. Structured this way so that it is a single
// allocation. This is the "header" for the set which is immediately followed by
// the name bytes. In the future, when we add an optimized version for small
// sets, that data can trail the nam (also, in a single allocation).
// All of this works because the Set is immutable. Only the Builder can build a
// set and that is only visible to the Builder.
pub const Set = extern struct {
    ref: u32, // atomic
    name_len: u16,
    kind: Kind,
    _pad: u8 = 0,
    data: extern union {
        roaring: *c.roaring_bitmap_t,
    },

    pub const Kind = enum(u8) {
        roaring,
    };

    const alignment: std.mem.Alignment = .of(Set);

    comptime {
        std.debug.assert(@sizeOf(Set) == 16);
    }

    // Creates an empty set
    pub fn init(allocator: Allocator, set_name: []const u8) !*Set {
        const handle = c.roaring_bitmap_create() orelse return error.OutOfMemory;
        errdefer c.roaring_bitmap_free(handle);
        return create(allocator, set_name, handle);
    }

    // A private, mutable copy (ref == 1) with the same name.
    pub fn clone(self: *const Set, allocator: Allocator) !*Set {
        switch (self.kind) {
            .roaring => {
                const handle = c.roaring_bitmap_copy(self.data.roaring) orelse return error.OutOfMemory;
                errdefer c.roaring_bitmap_free(handle);
                return create(allocator, self.name(), handle);
            },
        }
    }

    pub fn deinit(self: *Set, allocator: Allocator) void {
        if (@atomicRmw(u32, &self.ref, .Sub, 1, .acq_rel) != 1) {
            return;
        }
        switch (self.kind) {
            .roaring => c.roaring_bitmap_free(self.data.roaring),
        }
        allocator.free(self.allocation());
    }

    pub fn acquire(self: *Set) void {
        _ = @atomicRmw(u32, &self.ref, .Add, 1, .monotonic);
    }

    // Takes ownership of handle on success.
    fn create(allocator: Allocator, set_name: []const u8, handle: *c.roaring_bitmap_t) !*Set {
        if (set_name.len > std.math.maxInt(u16)) {
            return error.NameTooLong;
        }
        const buf = try allocator.alignedAlloc(u8, alignment, allocationSize(set_name.len));
        const self: *Set = @ptrCast(buf.ptr);
        self.* = .{
            .ref = 1,
            .kind = .roaring,
            .data = .{ .roaring = handle },
            .name_len = @intCast(set_name.len),
        };
        @memcpy(buf[@sizeOf(Set)..][0..set_name.len], set_name);
        return self;
    }

    pub fn name(self: *const Set) []const u8 {
        const ptr: [*]const u8 = @ptrCast(self);
        return ptr[@sizeOf(Set)..][0..self.name_len];
    }

    // name() is "facet\x00value". These split it.
    pub fn facetName(self: *const Set) []const u8 {
        const n = self.name();
        const sep = std.mem.indexOfScalar(u8, n, 0) orelse return n;
        return n[0..sep];
    }

    pub fn facetValue(self: *const Set) []const u8 {
        const n = self.name();
        const sep = std.mem.indexOfScalar(u8, n, 0) orelse return "";
        return n[sep + 1 ..];
    }

    pub fn format(self: *const Set, writer: *Io.Writer) !void {
        try writer.print("{s} {d} = [ ", .{ self.name(), self.count() });
        switch (self.kind) {
            .roaring => {
                _ = c.roaring_iterate(self.data.roaring, struct {
                    fn write(value: u32, ctx: ?*anyopaque) callconv(.c) bool {
                        var w: *Io.Writer = @ptrCast(@alignCast(ctx.?));
                        w.print("{d} ", .{value}) catch return false;
                        return true;
                    }
                }.write, writer);
            },
        }
        return writer.writeByte(']');
    }

    pub fn count(self: *const Set) u64 {
        return switch (self.kind) {
            .roaring => c.roaring_bitmap_get_cardinality(self.data.roaring),
        };
    }

    pub fn isEmpty(self: *const Set) bool {
        return switch (self.kind) {
            .roaring => c.roaring_bitmap_is_empty(self.data.roaring),
        };
    }

    // The result is a new, unnamed Set with a ref of 1.
    pub fn intersect(self: *const Set, allocator: Allocator, other: *const Set) !*Set {
        switch (self.kind) {
            .roaring => switch (other.kind) {
                .roaring => {
                    const handle = c.roaring_bitmap_and(self.data.roaring, other.data.roaring) orelse {
                        return error.OutOfMemory;
                    };
                    errdefer c.roaring_bitmap_free(handle);
                    return create(allocator, "", handle);
                },
            },
        }
    }

    pub fn intersectCount(self: *const Set, other: *const Set) u64 {
        return switch (self.kind) {
            .roaring => switch (other.kind) {
                .roaring => c.roaring_bitmap_and_cardinality(self.data.roaring, other.data.roaring),
            },
        };
    }

    // Only valid on an unpublished Set (i.e. in the Builder)
    pub fn optimize(self: *Set) void {
        switch (self.kind) {
            .roaring => {
                _ = c.roaring_bitmap_run_optimize(self.data.roaring);
                _ = c.roaring_bitmap_shrink_to_fit(self.data.roaring);
            },
        }
    }

    fn allocationSize(name_len: usize) usize {
        return @sizeOf(Set) + name_len;
    }

    fn allocation(self: *Set) []align(alignment.toByteUnits()) u8 {
        const ptr: [*]align(alignment.toByteUnits()) u8 = @ptrCast(self);
        return ptr[0..allocationSize(self.name_len)];
    }

    // HashMap context for maps keyed by *Set (the Set owns the key's name).
    pub const Context = struct {
        pub fn hash(_: Context, set: *Set) u64 {
            return hashName(set.name());
        }

        pub fn eql(_: Context, a: *Set, b: *Set) bool {
            return a == b or std.mem.eql(u8, a.name(), b.name());
        }
    };

    // Adapted context to look up a map keyed by *Set using a name.
    pub const NameContext = struct {
        name_hash: u64,

        pub fn init(n: []const u8) NameContext {
            return .{ .name_hash = hashName(n) };
        }

        pub fn hash(self: NameContext, _: []const u8) u64 {
            return self.name_hash;
        }

        pub fn eql(_: NameContext, n: []const u8, set: *Set) bool {
            return std.mem.eql(u8, n, set.name());
        }
    };

    pub const Map = std.HashMapUnmanaged(*Set, void, Context, std.hash_map.default_max_load_percentage);
};

pub const Lookup = struct {
    io: Io,
    storage: *Storage,
    allocator: Allocator,
    buckets: [bucket_count]Bucket,

    // must be a power of 2
    const bucket_count: usize = 8;

    pub fn init(db: *fdb.Database) !Lookup {
        comptime {
            std.debug.assert(std.math.isPowerOfTwo(bucket_count));
            std.debug.assert(@sizeOf(Bucket) % std.atomic.cache_line == 0);
        }

        var buckets: [bucket_count]Bucket = undefined;
        for (&buckets) |*b| {
            b.* = .{};
        }

        return .{
            .io = db.io,
            .storage = &db.storage,
            .allocator = db.allocator,
            .buckets = buckets,
        };
    }

    // assumes no more threads are using the database
    pub fn deinit(self: *Lookup) void {
        const allocator = self.allocator;
        for (&self.buckets) |*b| {
            b.deinit(allocator);
        }
    }

    // Called once, at startup, before any other thread has access. The sets
    // aren't persisted; they're rebuilt from every document's facet keys.
    pub fn loadAll(self: *Lookup) !void {
        const allocator = self.allocator;

        var it = try self.storage.getDocuments();
        defer it.deinit();

        while (it.next()) {
            const key = try it.key();
            defer Storage.free(key.ptr);
            if (key.len != 4) {
                return error.InvalidData;
            }
            const id: u32 = @bitCast(key[0..4].*);

            const value = try it.value();
            defer Storage.freeValue(value);

            var facets: Storage.FacetKeys = .{ .buf = value };
            while (try facets.next()) |facet_key| {
                const bucket, const ctx = self.getBucket(facet_key);
                const gop = try bucket.map.getOrPutAdapted(allocator, facet_key, ctx);
                if (gop.found_existing == false) {
                    errdefer bucket.map.removeByPtr(gop.key_ptr);
                    gop.key_ptr.* = try Set.init(allocator, facet_key);
                }
                const set = gop.key_ptr.*;
                switch (set.kind) {
                    .roaring => c.roaring_bitmap_add(set.data.roaring, id),
                }
            }
        }

        for (&self.buckets) |*bucket| {
            var sets = bucket.map.keyIterator();
            while (sets.next()) |set| {
                set.*.optimize();
            }
        }
    }

    // The caller must release the returned set.
    pub fn get(self: *Lookup, name: []const u8) ?*Set {
        const bucket, const ctx = self.getBucket(name);
        return bucket.get(self.io, name, ctx);
    }

    // A sorted (by name) snapshot of every set.
    pub fn iterator(self: *Lookup, opts: IteratorOpts) !Iterator {
        const io = self.io;
        const allocator = self.allocator;

        var list: std.ArrayList(*Set) = .empty;
        errdefer {
            for (list.items) |set| {
                set.deinit(allocator);
            }
            list.deinit(allocator);
        }

        for (&self.buckets) |*bucket| {
            bucket.mutex.lockSharedUncancelable(io);
            defer bucket.mutex.unlockShared(io);

            try list.ensureUnusedCapacity(allocator, bucket.map.count());
            var it = bucket.map.keyIterator();
            while (it.next()) |key_ptr| {
                const set = key_ptr.*;
                if (std.mem.startsWith(u8, set.name(), opts.prefix) == false) {
                    continue;
                }
                set.acquire();
                list.appendAssumeCapacity(set);
            }
        }

        // toOwnedSlice can fail (it may need to alloc+copy to shrink). If it
        // does, the list is left intact and the errdefer above releases the sets.
        const sets = try list.toOwnedSlice(allocator);

        if (opts.sort) {
            std.mem.sortUnstable(*Set, sets, {}, struct {
                fn lessThan(_: void, a: *Set, b: *Set) bool {
                    return std.mem.lessThan(u8, a.name(), b.name());
                }
            }.lessThan);

        }

        return .{ .allocator = allocator, .sets = sets };
    }

    pub const Iterator = struct {
        allocator: Allocator,
        sets: []*Set,
        i: usize = 0,

        pub fn deinit(self: *Iterator) void {
            for (self.sets) |set| {
                set.deinit(self.allocator);
            }
            self.allocator.free(self.sets);
        }

        // The returned set is valid until deinit. To keep it longer, acquire it.
        pub fn next(self: *Iterator) ?*Set {
            if (self.i == self.sets.len) {
                return null;
            }
            defer self.i += 1;
            return self.sets[self.i];
        }
    };

    // Ensures that publishing each of these sets cannot fail. This works so
    // long as std.HashMap has a count-based capacity guarantee (which **is**
    // the documented contract).
    pub fn reserve(self: *Lookup, sets: []const *Set) !void {
        const io = self.io;
        var missing: [bucket_count]u32 = @splat(0);

        // Lock-free reads are safe here, because only the Builder writes, this
        // is only called by the Builder, and there's only 1 Builder running
        // at a time.
        for (sets) |set| {
            if (set.isEmpty()) {
                // will be removed, not inserted
                continue;
            }

            const n = set.name();
            const bucket, const ctx = self.getBucket(n);
            if (bucket.map.containsAdapted(n, ctx) == false) {
                missing[bucketIndex(ctx.name_hash)] += 1;
            }
        }

        for (&self.buckets, missing) |*bucket, m| {
            if (m == 0) {
                continue;
            }
            bucket.mutex.lockUncancelable(io);
            defer bucket.mutex.unlock(io);
            try bucket.map.ensureUnusedCapacity(self.allocator, m);
        }
    }

    // Takes ownership of set. An empty set removes the entry. Every set must have
    // been passed to reserve first.
    pub fn publish(self: *Lookup, set: *Set) void {
        const io = self.io;
        const allocator = self.allocator;

        const bucket, const ctx = self.getBucket(set.name());
        const empty = set.isEmpty();

        const old: ?*Set = blk: {
            bucket.mutex.lockUncancelable(io);
            defer bucket.mutex.unlock(io);

            if (empty) {
                const kv = bucket.map.fetchRemoveAdapted(set.name(), ctx) orelse break :blk null;
                break :blk kv.key;
            }

            const gop = bucket.map.getOrPutAssumeCapacityAdapted(set.name(), ctx);
            const old: ?*Set = if (gop.found_existing) gop.key_ptr.* else null;
            // same name, so same hash/slot; swapping the key in-place is safe
            gop.key_ptr.* = set;
            break :blk old;
        };

        if (old) |o| {
            // release outside the lock, it can free a large bitmap
            o.deinit(allocator);
        }
        if (empty) {
            set.deinit(allocator);
        }
    }

    fn getBucket(self: *Lookup, name: []const u8) struct { *Bucket, Set.NameContext } {
        const ctx: Set.NameContext = .init(name);
        return .{ &self.buckets[bucketIndex(ctx.name_hash)], ctx };
    }

    fn bucketIndex(hash: u64) usize {
        return @intCast((hash >> 32) & (bucket_count - 1));
    }

    const Bucket = struct {
        mutex: Io.RwLock align(std.atomic.cache_line) = .init,
        map: Set.Map = .empty,

        fn deinit(self: *Bucket, allocator: Allocator) void {
            var it = self.map.keyIterator();
            while (it.next()) |set| {
                set.*.deinit(allocator);
            }
            self.map.deinit(allocator);
        }

        fn get(self: *Bucket, io: Io, name: []const u8, ctx: Set.NameContext) ?*Set {
            self.mutex.lockSharedUncancelable(io);
            defer self.mutex.unlockShared(io);
            const set = self.map.getKeyAdapted(name, ctx) orelse return null;
            set.acquire();
            return set;
        }
    };
};

fn hashName(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}
