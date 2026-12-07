const std = @import("std");
pub const c = @import("roaring_c");

const tuning = @import("tuning.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

// An immutable set of document ids. This is the header of a single
// allocation: it's followed by the name bytes and, for an array, the sorted
// document ids.
//
// A published set (one that's part of a Snapshot) has a name, "facet\x00value",
// and is an array exactly when count <= tuning.small_set_max. The results of
// intersect and unionAll are unnamed.
pub const Set = extern struct {
    count: u32,
    name_len: u16,
    kind: Kind,
    _pad: u8 = 0,
    roaring: ?*c.roaring_bitmap_t,

    const Kind = enum(u8) {
        array,
        roaring,
    };

    const alignment: std.mem.Alignment = .of(Set);

    comptime {
        std.debug.assert(@sizeOf(Set) == 16);
    }

    // docs must be sorted, without duplicates. They're copied.
    pub fn init(allocator: Allocator, set_name: []const u8, docs: []const u32) !*Set {
        if (docs.len <= tuning.small_set_max) {
            return initArray(allocator, set_name, docs);
        }
        const handle = c.roaring_bitmap_of_ptr(docs.len, docs.ptr) orelse return error.OutOfMemory;
        errdefer c.roaring_bitmap_free(handle);
        optimize(handle);
        return create(allocator, set_name, .roaring, @intCast(docs.len), handle);
    }

    // An array no matter how many docs there are.
    pub fn initArray(allocator: Allocator, set_name: []const u8, docs: []const u32) !*Set {
        const self = try create(allocator, set_name, .array, @intCast(docs.len), null);
        @memcpy(@constCast(self.array()), docs);
        return self;
    }

    // Takes ownership of handle on success.
    fn initRoaring(allocator: Allocator, set_name: []const u8, handle: *c.roaring_bitmap_t) !*Set {
        const cardinality = c.roaring_bitmap_get_cardinality(handle);
        if (cardinality > tuning.small_set_max) {
            return create(allocator, set_name, .roaring, @intCast(cardinality), handle);
        }
        const self = try create(allocator, set_name, .array, @intCast(cardinality), null);
        c.roaring_bitmap_to_uint32_array(handle, @constCast(self.array().ptr));
        c.roaring_bitmap_free(handle);
        return self;
    }

    // (old - removes) + adds, as a new set. adds and removes must be sorted,
    // without duplicates.
    pub fn apply(allocator: Allocator, old: ?*const Set, set_name: []const u8, adds: []const u32, removes: []const u32) !*Set {
        const o = old orelse return init(allocator, set_name, adds);

        switch (o.kind) {
            .array => {
                const buf = try allocator.alloc(u32, o.count + adds.len);
                defer allocator.free(buf);
                return init(allocator, set_name, buf[0..merge(buf, o.array(), adds, removes)]);
            },
            .roaring => {
                const handle = c.roaring_bitmap_copy(o.roaring) orelse return error.OutOfMemory;
                errdefer c.roaring_bitmap_free(handle);
                if (removes.len != 0) {
                    c.roaring_bitmap_remove_many(handle, removes.len, removes.ptr);
                }
                if (adds.len != 0) {
                    c.roaring_bitmap_add_many(handle, adds.len, adds.ptr);
                }
                optimize(handle);
                return initRoaring(allocator, set_name, handle);
            },
        }
    }

    // (base - removes) + adds into out, which must have room for
    // base.len + adds.len. Returns the length.
    fn merge(out: []u32, base: []const u32, adds: []const u32, removes: []const u32) usize {
        var i: usize = 0;
        var j: usize = 0;
        var r: usize = 0;
        var n: usize = 0;
        while (i < base.len or j < adds.len) {
            if (j < adds.len and (i == base.len or adds[j] <= base[i])) {
                if (i < base.len and base[i] == adds[j]) {
                    i += 1;
                }
                out[n] = adds[j];
                n += 1;
                j += 1;
                continue;
            }
            const doc = base[i];
            i += 1;
            while (r < removes.len and removes[r] < doc) {
                r += 1;
            }
            if (r < removes.len and removes[r] == doc) {
                continue;
            }
            out[n] = doc;
            n += 1;
        }
        return n;
    }

    fn optimize(handle: *c.roaring_bitmap_t) void {
        _ = c.roaring_bitmap_run_optimize(handle);
        _ = c.roaring_bitmap_shrink_to_fit(handle);
    }

    fn create(allocator: Allocator, set_name: []const u8, kind: Kind, cardinality: u32, handle: ?*c.roaring_bitmap_t) !*Set {
        if (set_name.len > std.math.maxInt(u16)) {
            return error.NameTooLong;
        }
        const buf = try allocator.alignedAlloc(u8, alignment, allocationSize(kind, set_name.len, cardinality));
        const self: *Set = @ptrCast(buf.ptr);
        self.* = .{
            .kind = kind,
            .count = cardinality,
            .roaring = handle,
            .name_len = @intCast(set_name.len),
        };
        @memcpy(buf[@sizeOf(Set)..][0..set_name.len], set_name);
        return self;
    }

    pub fn destroy(self: *const Set, allocator: Allocator) void {
        if (self.roaring) |handle| {
            c.roaring_bitmap_free(handle);
        }
        allocator.free(self.allocation());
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

    // The sorted document ids. Only for kind == .array.
    pub fn array(self: *const Set) []const u32 {
        std.debug.assert(self.kind == .array);
        const ptr: [*]align(alignment.toByteUnits()) const u8 = @ptrCast(self);
        const ids: [*]const u32 = @ptrCast(@alignCast(ptr + idsOffset(self.name_len)));
        return ids[0..self.count];
    }

    // Roughly how much memory it uses.
    pub fn sizeInBytes(self: *const Set) usize {
        const header = allocationSize(self.kind, self.name_len, self.count);
        return switch (self.kind) {
            .array => header,
            .roaring => header + c.roaring_bitmap_portable_size_in_bytes(self.roaring),
        };
    }

    pub fn isEmpty(self: *const Set) bool {
        return self.count == 0;
    }

    pub fn contains(self: *const Set, doc: u32) bool {
        return switch (self.kind) {
            .array => arrayContains(self.array(), doc),
            .roaring => c.roaring_bitmap_contains(self.roaring, doc),
        };
    }

    fn arrayContains(docs: []const u32, doc: u32) bool {
        var lo: usize = 0;
        var hi: usize = docs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (docs[mid] < doc) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo < docs.len and docs[lo] == doc;
    }

    // A new, unnamed set owned by the caller.
    pub fn intersect(allocator: Allocator, a: *const Set, b: *const Set) !*Set {
        if (a.kind == .roaring and b.kind == .roaring) {
            const handle = c.roaring_bitmap_and(a.roaring, b.roaring) orelse return error.OutOfMemory;
            errdefer c.roaring_bitmap_free(handle);
            return initRoaring(allocator, "", handle);
        }

        const small, const other = arrayFirst(a, b);
        const buf = try allocator.alloc(u32, small.count);
        defer allocator.free(buf);

        var n: usize = 0;
        var matches: Matches = .init(small, other);
        while (matches.next()) |doc| {
            buf[n] = doc;
            n += 1;
        }
        return initArray(allocator, "", buf[0..n]);
    }

    pub fn intersectCount(a: *const Set, b: *const Set) u32 {
        if (a.kind == .roaring and b.kind == .roaring) {
            return @intCast(c.roaring_bitmap_and_cardinality(a.roaring, b.roaring));
        }
        const small, const other = arrayFirst(a, b);
        var matches: Matches = .init(small, other);
        var n: u32 = 0;
        while (matches.next()) |_| {
            n += 1;
        }
        return n;
    }

    // a's documents that aren't in b. A new, unnamed set owned by the caller.
    pub fn difference(allocator: Allocator, a: *const Set, b: *const Set) !*Set {
        if (a.kind == .roaring) {
            const handle = switch (b.kind) {
                .roaring => c.roaring_bitmap_andnot(a.roaring, b.roaring),
                .array => c.roaring_bitmap_copy(a.roaring),
            } orelse return error.OutOfMemory;
            errdefer c.roaring_bitmap_free(handle);
            if (b.kind == .array and b.count != 0) {
                const docs = b.array();
                c.roaring_bitmap_remove_many(handle, docs.len, docs.ptr);
            }
            return initRoaring(allocator, "", handle);
        }

        const buf = try allocator.alloc(u32, a.count);
        defer allocator.free(buf);
        var n: usize = 0;
        for (a.array()) |doc| {
            if (b.contains(doc) == false) {
                buf[n] = doc;
                n += 1;
            }
        }
        return initArray(allocator, "", buf[0..n]);
    }

    // At least one of them is an array. If both are, the smaller one is first.
    fn arrayFirst(a: *const Set, b: *const Set) struct { *const Set, *const Set } {
        if (a.kind == .array and (b.kind == .roaring or a.count <= b.count)) {
            return .{ a, b };
        }
        return .{ b, a };
    }

    // The documents of an array that are also in another set.
    const Matches = struct {
        docs: []const u32,
        other: *const Set,
        i: usize = 0,
        j: usize = 0,

        fn init(small: *const Set, other: *const Set) Matches {
            return .{ .docs = small.array(), .other = other };
        }

        fn next(self: *Matches) ?u32 {
            switch (self.other.kind) {
                .roaring => while (self.i < self.docs.len) {
                    const doc = self.docs[self.i];
                    self.i += 1;
                    if (c.roaring_bitmap_contains(self.other.roaring, doc)) {
                        return doc;
                    }
                },
                .array => {
                    const others = self.other.array();
                    while (self.i < self.docs.len) {
                        const doc = self.docs[self.i];
                        self.i += 1;
                        while (self.j < others.len and others[self.j] < doc) {
                            self.j += 1;
                        }
                        if (self.j == others.len) {
                            self.i = self.docs.len;
                            return null;
                        }
                        if (others[self.j] == doc) {
                            return doc;
                        }
                    }
                },
            }
            return null;
        }
    };

    // A new, unnamed set owned by the caller.
    pub fn unionAll(allocator: Allocator, sets: []const *const Set) !*Set {
        var total: u64 = 0;
        var roarings: usize = 0;
        for (sets) |set| {
            total += set.count;
            roarings += @intFromBool(set.kind == .roaring);
        }

        if (roarings == 0 and total <= tuning.small_set_max) {
            const buf = try allocator.alloc(u32, @intCast(total));
            defer allocator.free(buf);
            var n: usize = 0;
            for (sets) |set| {
                @memcpy(buf[n..][0..set.count], set.array());
                n += set.count;
            }
            std.mem.sortUnstable(u32, buf, {}, std.sort.asc(u32));
            return initArray(allocator, "", buf[0..dedupe(buf)]);
        }

        const handle = blk: {
            if (roarings == 0) {
                break :blk c.roaring_bitmap_create() orelse return error.OutOfMemory;
            }
            const handles = try allocator.alloc(*const c.roaring_bitmap_t, roarings);
            defer allocator.free(handles);
            var n: usize = 0;
            for (sets) |set| {
                if (set.kind == .roaring) {
                    handles[n] = set.roaring.?;
                    n += 1;
                }
            }
            if (n == 1) {
                break :blk c.roaring_bitmap_copy(handles[0]) orelse return error.OutOfMemory;
            }
            break :blk c.roaring_bitmap_or_many(n, @ptrCast(handles.ptr)) orelse return error.OutOfMemory;
        };
        errdefer c.roaring_bitmap_free(handle);

        for (sets) |set| {
            if (set.kind == .array and set.count != 0) {
                const docs = set.array();
                c.roaring_bitmap_add_many(handle, docs.len, docs.ptr);
            }
        }
        return initRoaring(allocator, "", handle);
    }

    // Removes duplicates from sorted docs, returns the new length.
    fn dedupe(docs: []u32) usize {
        if (docs.len == 0) {
            return 0;
        }
        var n: usize = 1;
        for (docs[1..]) |doc| {
            if (doc != docs[n - 1]) {
                docs[n] = doc;
                n += 1;
            }
        }
        return n;
    }

    // Ors bit into marks[i * stride] for each docs[i] that's in the set. docs
    // is sorted.
    pub fn mark(self: *const Set, docs: []const u32, marks: []u8, stride: usize, bit: u8) void {
        if (self.count == 0 or docs.len == 0) {
            return;
        }
        // A few documents and a large set: looking each up costs less than
        // walking the set (about mark_lookup_cost of its documents).
        if (docs.len * mark_lookup_cost < self.count) {
            for (docs, 0..) |doc, i| {
                if (self.contains(doc)) {
                    marks[i * stride] |= bit;
                }
            }
            return;
        }

        var i: usize = 0;
        var buf: [512]u32 = undefined;
        var it = self.iterator();
        while (true) {
            const members = it.next(&buf);
            if (members.len == 0) {
                return;
            }
            for (members) |member| {
                while (docs[i] < member) {
                    i += 1;
                    if (i == docs.len) {
                        return;
                    }
                }
                if (docs[i] == member) {
                    marks[i * stride] |= bit;
                }
            }
        }
    }

    const mark_lookup_cost = if (tuning.tiny) 2 else 16;

    // Up to out.len documents in ascending order, skipping the first
    // `offset`. Returns how many were written.
    pub fn range(self: *const Set, offset: u64, out: []u32) usize {
        if (offset >= self.count) {
            return 0;
        }
        const n: usize = @intCast(@min(out.len, self.count - offset));
        switch (self.kind) {
            .array => @memcpy(out[0..n], self.array()[@intCast(offset)..][0..n]),
            .roaring => _ = c.roaring_bitmap_range_uint32_array(self.roaring, @intCast(offset), n, out.ptr),
        }
        return n;
    }

    pub fn iterator(self: *const Set) Iterator {
        var it: Iterator = .{ .set = self, .it = undefined };
        if (self.kind == .roaring) {
            c.roaring_iterator_init(self.roaring, &it.it);
        }
        return it;
    }

    // Document ids in ascending order, in batches.
    pub const Iterator = struct {
        set: *const Set,
        done: bool = false,
        it: c.roaring_uint32_iterator_t,

        // The next batch, empty at the end. It's either in buf or a slice of
        // the set; valid until the next call.
        pub fn next(self: *Iterator, buf: []u32) []const u32 {
            if (self.done) {
                return &.{};
            }
            switch (self.set.kind) {
                .array => {
                    self.done = true;
                    return self.set.array();
                },
                .roaring => {
                    const n = c.roaring_uint32_iterator_read(&self.it, buf.ptr, @intCast(buf.len));
                    if (n < buf.len) {
                        self.done = true;
                    }
                    return buf[0..n];
                },
            }
        }
    };

    pub fn format(self: *const Set, writer: *Io.Writer) !void {
        try writer.print("{s} {d} = [ ", .{ self.name(), self.count });
        var buf: [256]u32 = undefined;
        var it = self.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) {
                break;
            }
            for (docs) |doc| {
                try writer.print("{d} ", .{doc});
            }
        }
        return writer.writeByte(']');
    }

    fn idsOffset(name_len: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(Set) + name_len, @alignOf(u32));
    }

    fn allocationSize(kind: Kind, name_len: usize, cardinality: usize) usize {
        return switch (kind) {
            .roaring => @sizeOf(Set) + name_len,
            .array => idsOffset(name_len) + cardinality * @sizeOf(u32),
        };
    }

    fn allocation(self: *const Set) []align(alignment.toByteUnits()) u8 {
        const ptr: [*]align(alignment.toByteUnits()) u8 = @ptrCast(@constCast(self));
        return ptr[0..allocationSize(self.kind, self.name_len, self.count)];
    }
};

const testing = @import("testing.zig");
test "Set: operations against sorted slices" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    const allocator = testing.allocator;

    for (0..500) |_| {
        var arena_instance: std.heap.ArenaAllocator = .init(allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();

        const a_docs = try randomDocs(random, arena);
        const b_docs = try randomDocs(random, arena);
        const c_docs = try randomDocs(random, arena);

        const a = try Set.init(allocator, "a\x00x", a_docs);
        defer a.destroy(allocator);
        const b = try Set.init(allocator, "b", b_docs);
        defer b.destroy(allocator);
        const c_set = try Set.init(allocator, "", c_docs);
        defer c_set.destroy(allocator);

        try testing.expectEqual("a", a.facetName());
        try testing.expectEqual("x", a.facetValue());
        try expectSet(a, a_docs);
        try expectSet(b, b_docs);

        // intersect
        var both: std.ArrayList(u32) = .empty;
        for (a_docs) |doc| {
            if (std.mem.indexOfScalar(u32, b_docs, doc) != null) try both.append(arena, doc);
        }
        const intersection = try Set.intersect(allocator, a, b);
        defer intersection.destroy(allocator);
        try expectSet(intersection, both.items);
        try testing.expectEqual(both.items.len, Set.intersectCount(a, b));
        try testing.expectEqual(both.items.len, Set.intersectCount(b, a));

        // difference
        var only: std.ArrayList(u32) = .empty;
        for (a_docs) |doc| {
            if (std.mem.indexOfScalar(u32, b_docs, doc) == null) try only.append(arena, doc);
        }
        const without = try Set.difference(allocator, a, b);
        defer without.destroy(allocator);
        try expectSet(without, only.items);

        // mark
        const marks = try arena.alloc(u8, a_docs.len * 2 + 1);
        @memset(marks, 0);
        b.mark(a_docs, marks[1..], 2, 4);
        for (a_docs, 0..) |doc, i| {
            try testing.expectEqual(0, marks[i * 2]);
            const expected: u8 = if (std.mem.indexOfScalar(u32, b_docs, doc) != null) 4 else 0;
            try testing.expectEqual(expected, marks[i * 2 + 1]);
        }

        // union
        var any: std.ArrayList(u32) = .empty;
        try any.appendSlice(arena, a_docs);
        try any.appendSlice(arena, b_docs);
        try any.appendSlice(arena, c_docs);
        std.mem.sortUnstable(u32, any.items, {}, std.sort.asc(u32));
        any.shrinkRetainingCapacity(Set.dedupe(any.items));
        const all = try Set.unionAll(allocator, &.{ a, b, c_set });
        defer all.destroy(allocator);
        try expectSet(all, any.items);

        // apply: b's documents that aren't in a are added, c's that are
        // in a are removed
        var adds: std.ArrayList(u32) = .empty;
        for (b_docs) |doc| {
            if (std.mem.indexOfScalar(u32, a_docs, doc) == null) try adds.append(arena, doc);
        }
        var removes: std.ArrayList(u32) = .empty;
        var applied: std.ArrayList(u32) = .empty;
        for (a_docs) |doc| {
            if (std.mem.indexOfScalar(u32, c_docs, doc) != null) {
                try removes.append(arena, doc);
            } else {
                try applied.append(arena, doc);
            }
        }
        try applied.appendSlice(arena, adds.items);
        std.mem.sortUnstable(u32, applied.items, {}, std.sort.asc(u32));

        const next = try Set.apply(allocator, a, a.name(), adds.items, removes.items);
        defer next.destroy(allocator);
        try expectSet(next, applied.items);
        try testing.expectEqual(a.name(), next.name());
        // a wasn't touched
        try expectSet(a, a_docs);
    }
}

pub fn expectSet(set: *const Set, expected: []const u32) !void {
    try testing.expectEqual(expected.len, set.count);
    try testing.expectEqual(expected.len == 0, set.isEmpty());
    const kind: Set.Kind = if (expected.len <= tuning.small_set_max) .array else .roaring;
    try testing.expectEqual(kind, set.kind);

    var buf: [7]u32 = undefined;
    var it = set.iterator();
    var n: usize = 0;
    while (true) {
        const docs = it.next(&buf);
        if (docs.len == 0) {
            break;
        }
        try testing.expectEqualSlices(u32, expected[n..][0..docs.len], docs);
        n += docs.len;
    }
    try testing.expectEqual(expected.len, n);

    for (expected, 0..) |doc, i| {
        try testing.expectEqual(true, set.contains(doc));
        if (i + 1 == expected.len or expected[i + 1] != doc + 1) {
            try testing.expectEqual(false, set.contains(doc + 1));
        }
    }

    if (expected.len > 2) {
        var out: [3]u32 = undefined;
        try testing.expectEqual(3, set.range(expected.len - 3, &out));
        try testing.expectEqualSlices(u32, expected[expected.len - 3 ..], &out);
        try testing.expectEqual(1, set.range(expected.len - 1, &out));
        try testing.expectEqual(0, set.range(expected.len, &out));
    }
}

fn randomDocs(random: std.Random, arena: Allocator) ![]u32 {
    const len = random.uintLessThan(usize, if (random.boolean()) 6 else 300);
    const max: u32 = if (random.boolean()) 400 else 200_000;
    const docs = try arena.alloc(u32, len);
    for (docs) |*doc| {
        doc.* = random.uintLessThan(u32, max);
    }
    std.mem.sortUnstable(u32, docs, {}, std.sort.asc(u32));
    return docs[0..Set.dedupe(docs)];
}
