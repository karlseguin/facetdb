const std = @import("std");
const fdb = @import("facetdb");
pub const c = @import("roaring_c");

const Storage = @import("Storage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Index = @This();

const Handle = c.struct_roaring_bitmap_s;

handle: *Handle,

pub fn init() Index {
    return .{
        .handle = c.roaring_bitmap_create(),
    };
}

pub fn deinit(self: Index) void {
    c.roaring_bitmap_free(self.handle);
}

pub fn format(self: Index, writer: *Io.Writer) !void {
    try writer.print("{d} = [ ", .{self.count()});
    _ = c.roaring_iterate(self.handle, struct {
        fn write(value: u32, ctx: ?*anyopaque) callconv(.c) bool {
            var w: *Io.Writer = @ptrCast(@alignCast(ctx.?));
            w.print("{d} ", .{value}) catch {};
            return true;
        }
    }.write, writer);
    return writer.writeByte(']');
}

pub fn count(self: Index) usize {
    return c.roaring_bitmap_get_cardinality(self.handle);
}

pub fn intersect(self: Index, other: Index) !Index {
    const handle = c.roaring_bitmap_and(self.handle, other.handle) orelse {
        return error.IndexError;
    };
    return .{
        .handle = handle,
    };
}

pub fn intersectCount(self: Index, other: Index) u64 {
    return c.roaring_bitmap_and_cardinality(self.handle, other.handle);
}

pub fn serialize(self: Index, allocator: Allocator) ![]const u8 {
    const size = c.roaring_bitmap_portable_size_in_bytes(self.handle);
    const buf = try allocator.alloc(u8, size);
    const written = c.roaring_bitmap_portable_serialize(self.handle, buf.ptr);
    std.debug.assert(written == size);
    return buf;
}

pub fn optimize(self: Index) void {
    _ = c.roaring_bitmap_run_optimize(self.handle);
}

pub fn shrinkToFit(self: Index) void {
    _ = c.roaring_bitmap_shrink_to_fit(self.handle);
}

pub fn clone(self: Index) !Index {
    const h = c.roaring_bitmap_copy(self.handle);
    if (h == null) {
        return error.BitmapCloneFailure;
    }
    return .{
        .handle = h,
    };
}

pub fn isEmpty(self: Index) bool {
    return c.roaring_bitmap_is_empty(self.handle);
}

pub const Arc = struct {
    index: Index,
    ref: std.atomic.Value(u64) = .init(1),

    fn deinit(self: *Arc, allocator: Allocator) void {
        if (self.ref.fetchSub(1, .acq_rel) != 1) {
            return;
        }
        self.index.deinit();
        allocator.destroy(self);
    }

    fn acquire(self: *Arc) void {
        _ = self.ref.fetchAdd(1, .monotonic);
    }
};

pub const Lookup = struct {
    io: Io,
    storage: *Storage,
    allocator: Allocator,
    buckets: [bucket_count]Bucket,

    loading_mutex: Io.Mutex,
    loading_pool: std.heap.MemoryPool(Loading),
    loading: std.StringHashMapUnmanaged(*Loading),

    // must be a power of 2
    const bucket_count: usize = 4;

    pub fn init(db: *fdb.Database) Lookup {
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
            .loading = .empty,
            .loading_mutex = .init,
            .loading_pool = .empty,
        };
    }

    // assumes no more threads are using the database
    pub fn deinit(self: *Lookup) void {
        const allocator = self.allocator;

        {
            var it = self.loading.valueIterator();
            while (it.next()) |value_ptr| {
                self.loading_pool.destroy(value_ptr.*);
            }
            self.loading.deinit(allocator);
        }

        self.loading_pool.deinit(allocator);

        for (&self.buckets) |*b| {
            b.deinit(allocator);
        }
    }

    pub fn release(self: *const Lookup, arc: *Arc) void {
        arc.deinit(self.allocator);
    }

    pub fn getCached(self: *Lookup, name: []const u8) ?*Arc {
        const bucket, const key = self.getBucket(name);
        return bucket.getCached(self.io, key);
    }

    pub fn get(self: *Lookup, name: []const u8) !?*Arc {
        const io = self.io;

        const bucket, const key = self.getBucket(name);
        if (bucket.getCached(io, key)) |arc| {
            return arc;
        }

        const allocator = self.allocator;

        // TODO, can the loading-lock be per-bucket? Does it matter?
        self.loading_mutex.lockUncancelable(io);

        // try again, under lock, in case something slipped in. On a miss, this
        // also snapshots the bucket's generation, which loadAndCache uses to
        // detect a builder update that raced with its storage read.
        const gen = switch (bucket.getCachedOrGen(io, key)) {
            .arc => |arc| {
                self.loading_mutex.unlock(io);
                return arc;
            },
            .gen => |gen| gen,
        };

        const gop = self.loading.getOrPut(allocator, name) catch |err| {
            self.loading_mutex.unlock(io);
            return err;
        };

        if (gop.found_existing) {
            const loading = gop.value_ptr.*;
            loading.pending += 1;
            self.loading_mutex.unlock(io);

            const timeout: Io.Timeout = .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(1),
            } };
            loading.event.waitTimeout(io, timeout) catch |err| {
                self.releaseLoading(io, loading);
                return err;
            };
            return self.doneLoading(io, loading);
        }

        // we're responsible for loading it.
        const loading = self.loading_pool.create(allocator) catch |err| {
            _ = self.loading.remove(name);
            self.loading_mutex.unlock(io);
            return err;
        };
        loading.* = .{};
        gop.value_ptr.* = loading;
        self.loading_mutex.unlock(io);

        // Whether this succeeds or fails, we must publish the result, wake the
        // waiters and remove the entry from self.loading. The entry's key is
        // our caller's `name`, so it can't outlive this call.
        loading.result = self.loadAndCache(bucket, key, name, gen);
        loading.event.set(io);

        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        _ = self.loading.remove(name);
        return self.doneLoadingLocked(loading);
    }

    // Loads the index from storage and puts it in the bucket. `gen` is the
    // bucket generation snapshotted at the start of the get. If a concurrent
    // update happens mid-way through our load, we'll still return the arc, but
    // we won't store the stale value in the cache.
    fn loadAndCache(self: *Lookup, bucket: *Bucket, key: Bucket.Key, name: []const u8, gen: u64) LoadingError!*Arc {
        const allocator = self.allocator;

        const arc = try allocator.create(Arc);
        const index = blk: {
            errdefer allocator.destroy(arc);
            break :blk (try self.load(name)) orelse Index.init();
        };

        arc.* = .{ .index = index };
        errdefer self.release(arc);

        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);

        bucket.mutex.lockUncancelable(self.io);
        defer bucket.mutex.unlock(self.io);

        if (bucket.gen != gen) {
            allocator.free(owned);
            return arc;
        }

        const gop = try bucket.map.getOrPut(allocator, .{ .hash = key.hash, .name = owned });
        if (gop.found_existing) {
            // builder published a new version while we were loading, use it
            allocator.free(owned);
            arc.deinit(allocator);
        } else {
            gop.value_ptr.* = arc;
        }

        const cached = gop.value_ptr.*;
        cached.acquire(); // held by the Loading
        return cached;
    }

    const LoadingError = Storage.Error || error{OutOfMemory};
    pub fn load(self: *Lookup, name: []const u8) !?Index {
        const result = (try self.storage.getIndex(name)) orelse return null;
        defer result.deinit();
        return try deserialize(result.data);
    }

    // Publishes a newly committed index to the cache. Returns true if the cache
    // took ownership of idx.
    pub fn update(self: *Lookup, name: []const u8, idx: Index) bool {
        const io = self.io;
        const bucket, const key = self.getBucket(name);

        {
            bucket.mutex.lockUncancelable(io);
            defer bucket.mutex.unlock(io);

            // ensures that a concurrent read/load won't store the stale copy
            // into the cache if we don't find the cached entry here.
            bucket.gen += 1;
            if (bucket.map.contains(key) == false) {
                return false;
            }
        }

        // The entry was cached.
        const allocator = self.allocator;
        const arc = allocator.create(Arc) catch {
            // Leaving the entry would serve the pre-commit version forever.
            bucket.mutex.lockUncancelable(io);
            defer bucket.mutex.unlock(io);
            if (bucket.map.fetchRemove(key)) |kv| {
                allocator.free(kv.key.name);
                kv.value.deinit(allocator);
            }
            return false;
        };

        idx.shrinkToFit();
        arc.* = .{ .index = idx };

        bucket.mutex.lockUncancelable(io);
        defer bucket.mutex.unlock(io);

        const entry = bucket.map.getEntry(key) orelse {
            allocator.destroy(arc);
            return false;
        };
        entry.value_ptr.*.deinit(allocator);
        entry.value_ptr.* = arc;
        return true;
    }

    fn doneLoading(self: *Lookup, io: Io, loading: *Loading) !?*Arc {
        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        return self.doneLoadingLocked(loading);
    }

    fn doneLoadingLocked(self: *Lookup, loading: *Loading) !?*Arc {
        defer self.releaseLoadingLocked(loading);
        const arc = (try loading.result) orelse return null;
        arc.acquire();
        return arc;
    }

    fn releaseLoading(self: *Lookup, io: Io, loading: *Loading) void {
        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        self.releaseLoadingLocked(loading);
    }

    fn releaseLoadingLocked(self: *Lookup, loading: *Loading) void {
        if (loading.pending == 1) {
            release: {
                const arc = (loading.result catch break :release) orelse break :release;
                self.release(arc);
            }
            self.loading_pool.destroy(loading);
        } else {
            loading.pending -= 1;
        }
    }

    fn getBucket(self: *Lookup, name: []const u8) struct { *Bucket, Bucket.Key } {
        const hash = std.hash.Wyhash.hash(0, name);
        const bucket_index: usize = @intCast((hash >> 32) & (bucket_count - 1));
        return .{ &self.buckets[bucket_index], .{ .hash = hash, .name = name } };
    }

    const Loading = struct {
        pending: usize = 1,
        result: LoadingError!?*Arc = null,
        event: Io.Event = .unset,
    };

    const Bucket = struct {
        mutex: Io.RwLock align(std.atomic.cache_line) = .init,
        gen: u64 = 0,
        map: std.HashMapUnmanaged(Key, *Arc, Key.Context, std.hash_map.default_max_load_percentage) = .empty,

        const Key = struct {
            hash: u64,
            name: []const u8,

            pub const Context = struct {
                pub fn hash(_: Context, key: Key) u64 {
                    return key.hash;
                }

                pub fn eql(_: Context, a: Key, b: Key) bool {
                    if (a.hash != b.hash) {
                        return false;
                    }
                    return std.mem.eql(u8, a.name, b.name);
                }
            };
        };

        fn deinit(self: *Bucket, allocator: Allocator) void {
            var it = self.map.iterator();
            while (it.next()) |kv| {
                allocator.free(kv.key_ptr.name);
                kv.value_ptr.*.deinit(allocator);
            }
            self.map.deinit(allocator);
        }

        fn getCached(self: *Bucket, io: Io, key: Key) ?*Arc {
            self.mutex.lockSharedUncancelable(io);
            defer self.mutex.unlockShared(io);
            var arc = self.map.get(key) orelse return null;
            arc.acquire();
            return arc;
        }

        const CachedOrGen = union(enum) {
            arc: *Arc,
            gen: u64,
        };

        fn getCachedOrGen(self: *Bucket, io: Io, key: Key) CachedOrGen {
            self.mutex.lockSharedUncancelable(io);
            defer self.mutex.unlockShared(io);
            if (self.map.get(key)) |arc| {
                arc.acquire();
                return .{ .arc = arc };
            }
            return .{ .gen = self.gen };
        }
    };
};

fn deserialize(serialized: []const u8) !Index {
    const handle = c.roaring_bitmap_portable_deserialize_safe(serialized.ptr, serialized.len) orelse {
        return error.InvalidData;
    };
    return .{
        .handle = handle,
    };
}
