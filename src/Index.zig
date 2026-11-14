const std = @import("std");
const fdb = @import("facetdb");
const c = @import("roaring_c");

const Storage = @import("Storage.zig");
const concurrent = @import("concurrent/concurrent.zig");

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

pub fn load(serialized: []const u8) !Index {
    const handle = c.roaring_bitmap_portable_deserialize(serialized.ptr) orelse {
        return error.InvalidData;
    };
    return .{
        .handle = handle,
    };
}

pub fn deinit(self: Index) void {
    c.roaring_bitmap_free(self.handle);
}

pub fn optimize(self: Index) void {
    _ = c.roaring_bitmap_run_optimize(self.handle);
}

pub fn add(self: Index, value: u32) void {
    c.roaring_bitmap_add(self.handle, value);
}

pub fn remove(self: Index, value: u32) void {
    c.roaring_bitmap_remove(self.handle, value);
}

pub fn intersect(self: Index, other: Index) !Index {
    const handle = c.roaring_bitmap_and(self.handle, other.handle) orelse {
        return error.IndexError;
    };
    return .{
        .handle = handle,
    };
}

pub fn serialize(self: Index, allocator: Allocator) ![]const u8 {
    const size = c.roaring_bitmap_portable_size_in_bytes(self.handle);
    const buf = try allocator.alloc(u8, size);
    const written = c.roaring_bitmap_portable_serialize(self.handle, buf.ptr);
    std.debug.assert(written == size);
    return buf;
}

pub fn intersectCount(self: Index, other: Index) u64 {
    return c.roaring_bitmap_and_cardinality(self.handle, other.handle);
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

pub const Lookup = struct {
    db: *fdb.Database,
    indexes: concurrent.StringHashMap(Index),

    loading_mutex: Io.Mutex,
    loading_pool: std.heap.MemoryPool(Loading),
    loading: std.StringHashMapUnmanaged(*Loading),

    const Loading = struct {
        pending: usize = 1,
        result: LoadingError!?Index = null,
        event: Io.Event = .unset,
    };

    pub fn init(db: *fdb.Database) Lookup {
        return .{
            .db = db,
            .indexes = .init(db.io),
            .loading = .empty,
            .loading_mutex = .init,
            .loading_pool = .empty,
        };
    }

    // assumes no more threads are using the database
    pub fn deinit(self: *Lookup) void {
        const allocator = self.db.allocator;

        {
            var it = self.loading.valueIterator();
            while (it.next()) |value_ptr| {
                self.loading_pool.destroy(value_ptr.*);
            }
            self.loading.deinit(allocator);
        }

        self.loading_pool.deinit(allocator);

        {
            var it = self.indexes.map.iterator();
            while (it.next()) |kv| {
                allocator.free(kv.key_ptr.*);
                kv.value_ptr.deinit();
            }
            self.indexes.deinit(allocator);
        }
    }

    pub fn getCached(self: *Lookup, name: []const u8) ?Index {
        return self.indexes.get(name);
    }

    pub fn getOrLoad(self: *Lookup, name: []const u8) !?Index {
        if (self.indexes.get(name)) |idx| {
            return idx;
        }

        const db = self.db;
        const io = db.io;

        self.loading_mutex.lockUncancelable(io);
        if (self.indexes.get(name)) |idx| {
            self.loading_mutex.unlock(io);
            return idx;
        }

        const gop = self.loading.getOrPut(db.allocator, name) catch |err| {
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
                self.release(io, loading);
                return err;
            };
            return self.doneLoading(io, loading);
        }

        // we're responsible for loading it.
        const loading = self.loading_pool.create(db.allocator) catch |err| {
            _ = self.loading.remove(name);
            self.loading_mutex.unlock(io);
            return err;
        };
        loading.* = .{};
        gop.value_ptr.* = loading;
        self.loading_mutex.unlock(io);

        {
            const idx = (try self.load(name)) orelse Index.init();
            errdefer idx.deinit();

            const allocator = db.allocator;

            const owned = try allocator.dupe(u8, name);
            errdefer allocator.free(owned);
            try self.indexes.put(allocator, owned, idx);

            loading.result = idx;
        }
        loading.event.set(io);

        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        _ = self.loading.remove(name);
        return self.doneLoadingLocked(loading);
    }

    const LoadingError = Storage.Error || error{OutOfMemory};
    pub fn load(self: *Lookup, name: []const u8) !?Index {
        const db = self.db;
        const result = (try db.storage.getIndex(name)) orelse return null;
        defer result.deinit();

        return try Index.load(result.data);
    }

    fn doneLoading(self: *Lookup, io: Io, loading: *Loading) !?Index {
        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        return self.doneLoadingLocked(loading);
    }

    fn doneLoadingLocked(self: *Lookup, loading: *Loading) !?Index {
        const result = loading.result;
        self.releaseLocked(loading);
        return result;
    }

    fn release(self: *Lookup, io: Io, loading: *Loading) void {
        self.loading_mutex.lockUncancelable(io);
        defer self.loading_mutex.unlock(io);
        self.releaseLocked(loading);
    }

    fn releaseLocked(self: *Lookup, loading: *Loading) void {
        if (loading.pending == 1) {
            self.loading_pool.destroy(loading);
        } else {
            loading.pending -= 1;
        }
    }
};
