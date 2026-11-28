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

    // The result is a new unnamed Set with a ref of 1.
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

    // Only valid on an unpublished Set, e.g. one returned by intersect.
    pub fn intersectInPlace(self: *Set, other: *const Set) void {
        switch (self.kind) {
            .roaring => switch (other.kind) {
                .roaring => c.roaring_bitmap_and_inplace(self.data.roaring, other.data.roaring),
            },
        }
    }

    // The result is a new, unnamed Set with a ref of 1.
    pub fn unionAll(allocator: Allocator, sets: []const *const Set) !*Set {
        const handles = try allocator.alloc(*const c.roaring_bitmap_t, sets.len);
        defer allocator.free(handles);
        for (sets, handles) |set, *h| {
            h.* = switch (set.kind) {
                .roaring => set.data.roaring,
            };
        }
        const handle = c.roaring_bitmap_or_many(handles.len, @ptrCast(handles.ptr)) orelse {
            return error.OutOfMemory;
        };
        errdefer c.roaring_bitmap_free(handle);
        return create(allocator, "", handle);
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

// A refcounted, immutable, sorted list of a node's child set names.
pub const Children = struct {
    ref: u32, // atomic
    bytes: []u8,
    names: [][]const u8, // slices into bytes

    // names must be sorted. They're copied.
    fn init(allocator: Allocator, names: []const []const u8) !*Children {
        var total: usize = 0;
        for (names) |n| {
            total += n.len;
        }

        const self = try allocator.create(Children);
        errdefer allocator.destroy(self);

        const bytes = try allocator.alloc(u8, total);
        errdefer allocator.free(bytes);

        const list = try allocator.alloc([]const u8, names.len);

        var pos: usize = 0;
        for (names, list) |n, *l| {
            @memcpy(bytes[pos..][0..n.len], n);
            l.* = bytes[pos..][0..n.len];
            pos += n.len;
        }

        self.* = .{ .ref = 1, .names = list, .bytes = bytes };
        return self;
    }

    // Takes ownership of bytes on success. ends[i] is where name i ends. The
    // names don't have to be sorted, but must all share the first
    // prefix_len bytes (i.e. parent ++ boundary), which sorting skips.
    fn initOwned(allocator: Allocator, bytes: []u8, ends: []const usize, prefix_len: usize) !*Children {
        if (comptime fdb.IS_DEBUG) {
            var start: usize = 0;
            const prefix = bytes[0..prefix_len];
            for (ends) |end| {
                std.debug.assert(std.mem.eql(u8, prefix, bytes[start..start + prefix_len]));
                start = end;
            }
        }

        const self = try allocator.create(Children);
        errdefer allocator.destroy(self);

        const names = try allocator.alloc([]const u8, ends.len);

        var start: usize = 0;
        for (ends, names) |end, *n| {
            n.* = bytes[start..end];
            start = end;
        }

        std.mem.sortUnstable([]const u8, names, prefix_len, struct {
            fn lessThan(skip: usize, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a[skip..], b[skip..]);
            }
        }.lessThan);

        self.* = .{ .ref = 1, .names = names, .bytes = bytes };
        return self;
    }

    pub fn deinit(self: *Children, allocator: Allocator) void {
        if (@atomicRmw(u32, &self.ref, .Sub, 1, .acq_rel) != 1) {
            return;
        }
        allocator.free(self.names);
        allocator.free(self.bytes);
        allocator.destroy(self);
    }

    pub fn acquire(self: *Children) void {
        _ = @atomicRmw(u32, &self.ref, .Add, 1, .monotonic);
    }

    // old with the changes applied. The changes must be sorted by name.
    fn merge(allocator: Allocator, old: *const Children, changes: []const Plan.Structural) !*Children {
        var names: std.ArrayList([]const u8) = try .initCapacity(allocator, old.names.len + changes.len);
        defer names.deinit(allocator);

        var i: usize = 0;
        for (changes) |change| {
            const n = change.set.name();
            while (i < old.names.len and std.mem.lessThan(u8, old.names[i], n)) : (i += 1) {
                names.appendAssumeCapacity(old.names[i]);
            }
            if (i < old.names.len and std.mem.eql(u8, old.names[i], n)) {
                i += 1;
            }
            if (change.added) {
                names.appendAssumeCapacity(n);
            }
        }
        names.appendSliceAssumeCapacity(old.names[i..]);
        return init(allocator, names.items);
    }
};

// What an update changes, prepared before the Builder commits so that
// publishing can't fail.
pub const Plan = struct {
    sets: []const *Set,

    // sets that are added or removed, sorted by (parent, name)
    structural: []Structural,

    // structural, grouped by parent
    groups: []Group,

    const Structural = struct {
        parent: []const u8,
        set: *Set,
        added: bool,
    };

    const Group = struct {
        parent: []const u8,
        changes: []const Structural,
        // The parent's new list, if it was cached when we prepared.
        list: ?*Children,
    };

    pub fn deinit(self: *Plan, allocator: Allocator) void {
        for (self.groups) |g| {
            if (g.list) |l| {
                l.deinit(allocator);
            }
        }
        allocator.free(self.groups);
        allocator.free(self.structural);
    }
};

fn isOneOf(needle: []const u8, haystack: []const []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, needle, h)) {
            return true;
        }
    }
    return false;
}

// name:a/b => name:a, name:a => name
fn parentKey(key: []const u8, sep: u8) []const u8 {
    const name_end = std.mem.indexOfScalar(u8, key, 0) orelse return key;
    const pos = std.mem.lastIndexOfScalar(u8, key[name_end + 1 ..], sep) orelse return key[0..name_end];
    return key[0 .. name_end + 1 + pos];
}

pub const Lookup = struct {
    io: Io,
    storage: *Storage,
    allocator: Allocator,
    buckets: [bucket_count]Bucket,
    hierarchy_sep: u8,

    // Lazily populated parent key => children.
    children_mutex: Io.Mutex,
    children: std.StringHashMapUnmanaged(*Children),

    // Held by the Builder from prepare through publish, and by a getChildren
    // miss while it scans. The Builder can't publish while a miss scans and a
    // miss can't cache a list the Builder didn't prepare for.
    structure_mutex: Io.Mutex,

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
            .hierarchy_sep = db.hierarchy_sep,
            .children_mutex = .init,
            .children = .empty,
            .structure_mutex = .init,
        };
    }

    // assumes no more threads are using the database
    pub fn deinit(self: *Lookup) void {
        const allocator = self.allocator;
        for (&self.buckets) |*b| {
            b.deinit(allocator);
        }

        var it = self.children.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit(allocator);
        }
        self.children.deinit(allocator);
    }

    // Called once, at startup, before any other thread has access. The sets
    // aren't persisted; they're rebuilt from every document's facet keys.
    pub fn loadAll(self: *Lookup) !void {
        const allocator = self.allocator;

        var expanded: Storage.FacetKeys.Expanded = .{};
        defer expanded.deinit(allocator);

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

            const facets: Storage.FacetKeys = .{ .buf = value };
            try facets.expand(allocator, &expanded, self.hierarchy_sep);
            for (expanded.keys.items) |facet_key| {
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

    // Called once, at startup, after loadAll. Caches the children of every
    // node (that has children) of these facets, in a single pass over the sets.
    pub fn preload(self: *Lookup, facets: []const []const u8) !void {
        if (facets.len == 0) {
            return;
        }
        const allocator = self.allocator;

        const Pending = struct {
            bytes: std.ArrayList(u8) = .empty,
            ends: std.ArrayList(usize) = .empty,
        };

        // keys are slices of set names, which can't change during startup
        var pending: std.StringHashMapUnmanaged(Pending) = .empty;
        defer {
            var it = pending.valueIterator();
            while (it.next()) |p| {
                p.bytes.deinit(allocator);
                p.ends.deinit(allocator);
            }
            pending.deinit(allocator);
        }

        for (&self.buckets) |*bucket| {
            var it = bucket.map.keyIterator();
            while (it.next()) |key_ptr| {
                const n = key_ptr.*.name();
                const name_end = std.mem.indexOfScalar(u8, n, 0) orelse continue;
                if (isOneOf(n[0..name_end], facets) == false) {
                    continue;
                }

                const gop = try pending.getOrPut(allocator, parentKey(n, self.hierarchy_sep));
                if (gop.found_existing == false) {
                    gop.value_ptr.* = .{};
                }
                const p = gop.value_ptr;
                try p.bytes.appendSlice(allocator, n);
                try p.ends.append(allocator, p.bytes.items.len);
            }
        }

        try self.children.ensureUnusedCapacity(allocator, pending.count());

        var it = pending.iterator();
        while (it.next()) |kv| {
            const p = kv.value_ptr;

            const bytes = try p.bytes.toOwnedSlice(allocator);
            errdefer allocator.free(bytes);

            const list = try Children.initOwned(allocator, bytes, p.ends.items, kv.key_ptr.len + 1);
            errdefer list.deinit(allocator);

            const key = try allocator.dupe(u8, kv.key_ptr.*);
            self.children.putAssumeCapacity(key, list);
        }
    }

    // The caller must release the returned set.
    pub fn get(self: *Lookup, name: []const u8) ?*Set {
        const bucket, const ctx = self.getBucket(name);
        return bucket.get(self.io, name, ctx);
    }

    // The caller must release the returned list.
    pub fn getChildren(self: *Lookup, parent: []const u8) !*Children {
        const io = self.io;
        const allocator = self.allocator;

        if (self.cachedChildren(parent)) |list| {
            return list;
        }

        self.structure_mutex.lockUncancelable(io);
        defer self.structure_mutex.unlock(io);

        // a miss on the same parent might have cached it while we waited
        if (self.cachedChildren(parent)) |list| {
            return list;
        }

        const list = try self.scanChildren(parent);
        errdefer list.deinit(allocator);

        const key = try allocator.dupe(u8, parent);
        errdefer allocator.free(key);

        {
            self.children_mutex.lockUncancelable(io);
            defer self.children_mutex.unlock(io);
            try self.children.put(allocator, key, list);
        }
        list.acquire();
        return list;
    }

    fn cachedChildren(self: *Lookup, parent: []const u8) ?*Children {
        const io = self.io;
        self.children_mutex.lockUncancelable(io);
        defer self.children_mutex.unlock(io);
        const list = self.children.get(parent) orelse return null;
        list.acquire();
        return list;
    }

    fn scanChildren(self: *Lookup, parent: []const u8) !*Children {
        const io = self.io;
        const allocator = self.allocator;

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);

        var ends: std.ArrayList(usize) = .empty;
        defer ends.deinit(allocator);

        // name => name:x, name:a => name:a/x
        const sep = self.hierarchy_sep;
        const boundary: u8 = if (std.mem.indexOfScalar(u8, parent, 0) == null) 0 else sep;

        for (&self.buckets) |*bucket| {
            bucket.mutex.lockSharedUncancelable(io);
            defer bucket.mutex.unlockShared(io);

            var it = bucket.map.keyIterator();
            while (it.next()) |key_ptr| {
                // Copied under the bucket's lock: an update can replace (and
                // free) the set once we release it.
                const n = key_ptr.*.name();

                if (std.mem.startsWith(u8, n, parent) == false) {
                    continue;
                }
                if (n.len < parent.len + 2 or n[parent.len] != boundary) {
                    continue;
                }
                if (std.mem.indexOfScalarPos(u8, n, parent.len + 1, sep) != null) {
                    continue;
                }
                try bytes.appendSlice(allocator, n);
                try ends.append(allocator, bytes.items.len);
            }
        }

        const owned = try bytes.toOwnedSlice(allocator);
        errdefer allocator.free(owned);
        return Children.initOwned(allocator, owned, ends.items, parent.len + 1);
    }

    // Everything that can fail about publishing these sets. Called by the
    // Builder before it commits. structure_mutex must be held from here
    // through publish.
    pub fn prepare(self: *Lookup, sets: []const *Set) !Plan {
        const allocator = self.allocator;

        try self.reserve(sets);

        const structural = blk: {
            var list: std.ArrayList(Plan.Structural) = .empty;
            errdefer list.deinit(allocator);
            for (sets) |set| {
                if (self.isStructural(set) == false) {
                    continue;
                }
                try list.append(allocator, .{
                    .set = set,
                    .added = set.isEmpty() == false,
                    .parent = parentKey(set.name(), self.hierarchy_sep),
                });
            }
            break :blk try list.toOwnedSlice(allocator);
        };
        errdefer allocator.free(structural);

        std.mem.sortUnstable(Plan.Structural, structural, {}, struct {
            fn lessThan(_: void, a: Plan.Structural, b: Plan.Structural) bool {
                return switch (std.mem.order(u8, a.parent, b.parent)) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.lessThan(u8, a.set.name(), b.set.name()),
                };
            }
        }.lessThan);

        var groups: std.ArrayList(Plan.Group) = .empty;
        errdefer {
            for (groups.items) |g| {
                if (g.list) |l| {
                    l.deinit(allocator);
                }
            }
            groups.deinit(allocator);
        }

        var start: usize = 0;
        while (start < structural.len) {
            const parent = structural[start].parent;
            var end = start + 1;
            while (end < structural.len and std.mem.eql(u8, structural[end].parent, parent)) {
                end += 1;
            }
            const changes = structural[start..end];
            start = end;

            // No lock: with structure_mutex held, only hits (which read) can
            // touch the cache, and only publish can replace o.
            try groups.ensureUnusedCapacity(allocator, 1);
            const list = if (self.children.get(parent)) |o| try Children.merge(allocator, o, changes) else null;
            groups.appendAssumeCapacity(.{ .parent = parent, .changes = changes, .list = list });
        }

        return .{
            .sets = sets,
            .structural = structural,
            .groups = try groups.toOwnedSlice(allocator),
        };
    }

    // Takes ownership of every set in the plan. Can't fail.
    pub fn publish(self: *Lookup, plan: *Plan) void {
        const io = self.io;
        const allocator = self.allocator;

        // Updates to existing sets don't change any list.
        for (plan.sets) |set| {
            if (self.isStructural(set) == false) {
                self.publishSet(set);
            }
        }

        if (plan.structural.len == 0) {
            return;
        }

        // Before publishing the structural sets: a removed set is freed, and
        // g.parent is a slice of its name.
        {
            self.children_mutex.lockUncancelable(io);
            defer self.children_mutex.unlock(io);
            for (plan.groups) |*g| {
                // structure_mutex: what was cached in prepare still is, and
                // nothing else has been
                const list = g.list orelse {
                    std.debug.assert(self.children.contains(g.parent) == false);
                    continue;
                };
                const entry = self.children.getPtr(g.parent).?;
                entry.*.deinit(allocator);
                entry.* = list;
                g.list = null;
            }
        }

        for (plan.structural) |s| {
            self.publishSet(s.set);
        }
    }

    // Added (new and not empty) or removed (exists and now empty). Lock-free
    // read, see reserve.
    fn isStructural(self: *Lookup, set: *Set) bool {
        const n = set.name();
        const bucket, const ctx = self.getBucket(n);
        return bucket.map.containsAdapted(n, ctx) == set.isEmpty();
    }

    // Ensures that publishing each of these sets cannot fail. This works so
    // long as std.HashMap has a count-based capacity guarantee (which **is**
    // the documented contract).
    fn reserve(self: *Lookup, sets: []const *Set) !void {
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
    fn publishSet(self: *Lookup, set: *Set) void {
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
