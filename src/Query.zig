const std = @import("std");

const Snapshot = @import("Snapshot.zig");
const Sorted = @import("Sorted.zig");
const Set = @import("Set.zig").Set;

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Query = @This();

// 0 is fine, it means: don't return documents, just return total and facets
limit: u32 = 0,
offset: u32 = 0,
sort: ?Sort = null,
facets: []const Facet = &.{},
clauses: []const Clause = &.{},

// Force how to sorts/counts. Used for testing
sorting: Sorting = .auto,
counting: Counting = .auto,

// Values within a clause are OR'd
pub const Clause = struct {
    name: []const u8,
    values: []const []const u8,
};

pub const Facet = struct {
    // Not an isolated one (Config.isolated): error.IsolatedFacet
    name: []const u8,
    parent: []const u8 = "",
    order: Order = .name,
    // 0 for every value
    limit: u32 = 0,
    // Values with less than min_count documents are left out
    min_count: u32 = 1,
    // Count as if the query had no clause for this facet
    disjunctive: bool = true,

    pub const Order = enum {
        name,
        count, // highest first, then by name
    };
};

const Sort = struct {
    // A Config.sort_fields
    field: []const u8,
    // Regardless of order, documents
    desc: bool = false,
};

pub const Counting = enum {
    auto,
    forward, // one pass over the matching documents, using the forward index
    sets, // intersect each value's set with the matching documents
};

pub const Sorting = enum {
    auto,
    walk, // walk the sorted index, keep the documents that match
    gather, // look up the value of each matching document, keep the top ones
};

pub const Value = struct {
    count: u32,
    value: []const u8,
    has_children: bool,
};

pub const Panel = struct {
    name: []const u8,
    parent: []const u8,
    values: []const Value,
};

pub const Result = struct {
    total: u32, // # of matching documents
    docs: []const u32,
    // Mapped id mode: the key of each of docs (set by the Database)
    keys: []const []const u8 = &.{},
    facets: []const Panel, // One per Query.facets, in the same order
    generation: u64,

    snapshot: *Snapshot, // values are slices into this snapshot
    arena: ArenaAllocator,

    pub fn deinit(self: *Result) void {
        self.snapshot.release();
        self.arena.deinit();
    }
};

// On success, the result owns the caller's reference to snapshot.
pub fn run(q: Query, allocator: Allocator, snapshot: *Snapshot, schema: *const Snapshot.Schema) !Result {
    var arena = ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var scratch = ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var exec: Exec = .{
        .q = q,
        .gpa = allocator,
        .snapshot = snapshot,
        .scratch = scratch.allocator(),
    };
    defer exec.deinit();

    for (q.facets) |facet| {
        if (schema.isIsolated(facet.name)) {
            return error.IsolatedFacet;
        }
    }

    const sorted: ?*const Sorted = blk: {
        const sort = q.sort orelse break :blk null;
        const field = schema.sortField(sort.field) orelse return error.UnknownSortField;
        break :blk &snapshot.sorts[field];
    };

    exec.clause_sets = try exec.scratch.alloc(*const Set, q.clauses.len);
    for (q.clauses, exec.clause_sets) |clause, *set| {
        set.* = try exec.evaluateClause(clause);
    }
    const matches = try exec.intersectClauses(null);

    return .{
        .total = matches.count,
        .docs = try exec.page(arena.allocator(), matches, sorted),
        .facets = try exec.panels(arena.allocator(), matches),
        .generation = snapshot.generation,
        .snapshot = snapshot,
        .arena = arena,
    };
}

const Exec = struct {
    q: Query,
    snapshot: *const Snapshot,
    scratch: Allocator,
    gpa: Allocator,
    // one per clause, either a set of the snapshot or one of ours
    clause_sets: []*const Set = &.{},
    // sets we created
    owned: std.ArrayList(*const Set) = .empty,
    key: std.ArrayList(u8) = .empty,
    // what baseWithout already figured out
    bases: std.ArrayList(Base) = .empty,

    const Base = struct {
        name: []const u8,
        set: *const Set,
    };

    fn deinit(self: *Exec) void {
        for (self.owned.items) |set| {
            set.destroy(self.gpa);
        }
    }

    fn own(self: *Exec, set: *const Set) !*const Set {
        self.owned.append(self.scratch, set) catch |err| {
            set.destroy(self.gpa);
            return err;
        };
        return set;
    }

    // "name" or "name\x00value". Valid until the next call.
    fn makeKey(self: *Exec, name: []const u8, facet_value: ?[]const u8) ![]const u8 {
        self.key.clearRetainingCapacity();
        try self.key.appendSlice(self.scratch, name);
        if (facet_value) |v| {
            try self.key.append(self.scratch, 0);
            try self.key.appendSlice(self.scratch, v);
        }
        return self.key.items;
    }

    // The clause's values OR'd.
    fn evaluateClause(self: *Exec, clause: Clause) !*const Set {
        var found: std.ArrayList(*const Set) = .empty;
        try found.ensureTotalCapacity(self.scratch, clause.values.len);
        for (clause.values) |v| {
            const set = self.snapshot.get(try self.makeKey(clause.name, v)) orelse continue;
            found.appendAssumeCapacity(set);
        }
        return switch (found.items.len) {
            0 => self.own(try Set.initArray(self.gpa, "", &.{})),
            1 => found.items[0],
            else => self.own(try Set.unionAll(self.gpa, found.items)),
        };
    }

    // Every clause AND'd, except the ones for the facet `without`.
    fn intersectClauses(self: *Exec, without: ?[]const u8) !*const Set {
        const sets = try self.scratch.alloc(*const Set, self.clause_sets.len);
        var len: usize = 0;
        for (self.q.clauses, self.clause_sets) |clause, set| {
            if (without) |name| {
                if (std.mem.eql(u8, clause.name, name)) {
                    continue;
                }
            }
            sets[len] = set;
            len += 1;
        }
        if (len == 0) {
            return self.snapshot.all;
        }

        // smallest first: the result can only shrink
        std.mem.sortUnstable(*const Set, sets[0..len], {}, struct {
            fn lessThan(_: void, a: *const Set, b: *const Set) bool {
                return a.count < b.count;
            }
        }.lessThan);

        var result = sets[0];
        for (sets[1..len]) |set| {
            if (result.count == 0) {
                break;
            }
            result = try self.own(try Set.intersect(self.gpa, result, set));
        }
        return result;
    }

    fn page(self: *Exec, arena: Allocator, matches: *const Set, sorted: ?*const Sorted) ![]const u32 {
        const q = self.q;
        if (q.limit == 0 or q.offset >= matches.count) {
            return &.{};
        }
        const len: usize = @min(q.limit, matches.count - q.offset);
        const docs = try arena.alloc(u32, len);

        const index = sorted orelse {
            const written = matches.range(q.offset, docs);
            std.debug.assert(written == len);
            return docs;
        };

        const use_walk = switch (q.sorting) {
            .walk => true,
            .gather => false,
            .auto => blk: {
                if (matches.kind == .array or index.count == 0) {
                    break :blk false;
                }
                // Walking finds a match every index.count / matches.count
                // steps (if what matches is spread evenly), and a step
                // costs about 8 times what gathering one document does.
                const wanted: u64 = q.offset + len;
                const steps = wanted * index.count / matches.count;
                break :blk steps * 8 < matches.count;
            },
        };

        if (use_walk) {
            self.walk(matches, index, docs);
        } else {
            try self.gather(matches, index, docs);
        }
        return docs;
    }

    const Collector = struct {
        skip: usize,
        out: []u32,
        len: usize = 0,

        // false once full
        fn add(self: *Collector, doc: u32) bool {
            if (self.skip != 0) {
                self.skip -= 1;
                return true;
            }
            self.out[self.len] = doc;
            self.len += 1;
            return self.len < self.out.len;
        }
    };

    fn walk(self: *Exec, matches: *const Set, index: *const Sorted, out: []u32) void {
        var collector: Collector = .{ .skip = self.q.offset, .out = out };

        const leaves = index.leaves;
        if (self.q.sort.?.desc) {
            var l = leaves.len;
            while (l != 0) {
                l -= 1;
                const docs = leaves[l].slice();
                var i = docs.len;
                while (i != 0) {
                    i -= 1;
                    if (matches.contains(docs[i]) and collector.add(docs[i]) == false) {
                        return;
                    }
                }
            }
        } else {
            for (leaves) |leaf| {
                for (leaf.slice()) |doc| {
                    if (matches.contains(doc) and collector.add(doc) == false) {
                        return;
                    }
                }
            }
        }

        // what's left doesn't have a value
        var buf: [512]u32 = undefined;
        var it = matches.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) {
                break;
            }
            for (docs) |doc| {
                if (Sorted.isMissing(index.get(doc)) and collector.add(doc) == false) {
                    return;
                }
            }
        }
        unreachable;
    }

    const Entry = struct {
        value: f64,
        doc: u32,

        // a is before b in the results
        fn before(desc: bool, a: Entry, b: Entry) bool {
            const a_missing = Sorted.isMissing(a.value);
            const b_missing = Sorted.isMissing(b.value);
            if (a_missing or b_missing) {
                if (a_missing != b_missing) {
                    return b_missing;
                }
                return a.doc < b.doc;
            }
            if (a.value != b.value) {
                return if (desc) a.value > b.value else a.value < b.value;
            }
            return if (desc) a.doc > b.doc else a.doc < b.doc;
        }
    };

    fn gather(self: *Exec, matches: *const Set, index: *const Sorted, out: []u32) !void {
        const desc = self.q.sort.?.desc;

        // The first offset + limit entries, as a heap with the last of them
        // at the root.
        const heap = try self.scratch.alloc(Entry, self.q.offset + out.len);
        var len: usize = 0;

        var buf: [512]u32 = undefined;
        var it = matches.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) {
                break;
            }
            for (docs) |doc| {
                const entry: Entry = .{ .value = index.get(doc), .doc = doc };
                if (len < heap.len) {
                    // sift up
                    var i = len;
                    len += 1;
                    while (i != 0) {
                        const parent = (i - 1) / 2;
                        if (Entry.before(desc, heap[parent], entry) == false) {
                            break;
                        }
                        heap[i] = heap[parent];
                        i = parent;
                    }
                    heap[i] = entry;
                    continue;
                }
                if (Entry.before(desc, entry, heap[0]) == false) {
                    continue;
                }
                // replace the root, sift down
                var i: usize = 0;
                while (true) {
                    var child = 2 * i + 1;
                    if (child >= len) {
                        break;
                    }
                    if (child + 1 < len and Entry.before(desc, heap[child], heap[child + 1])) {
                        child += 1;
                    }
                    if (Entry.before(desc, entry, heap[child]) == false) {
                        break;
                    }
                    heap[i] = heap[child];
                    i = child;
                }
                heap[i] = entry;
            }
        }
        std.debug.assert(len == heap.len);

        std.mem.sortUnstable(Entry, heap, desc, Entry.before);
        for (heap[self.q.offset..], out) |entry, *doc| {
            doc.* = entry.doc;
        }
    }

    const Request = struct {
        // the slot ids of the values, sorted by name
        ids: []const u32,
        // what to count them in
        base: *const Set,
        counts: []u32,
    };

    fn panels(self: *Exec, arena: Allocator, matches: *const Set) ![]const Panel {
        const q = self.q;
        const snapshot = self.snapshot;

        const result = try arena.alloc(Panel, q.facets.len);
        const requests = try self.scratch.alloc(Request, q.facets.len);

        for (q.facets, requests) |facet, *request| {
            request.* = .{ .ids = &.{}, .base = matches, .counts = &.{} };
            const key = try self.makeKey(facet.name, if (facet.parent.len == 0) null else facet.parent);
            const parent = snapshot.find(key) orelse continue;
            request.ids = snapshot.children(parent);
            request.counts = try self.scratch.alloc(u32, request.ids.len);
            if (facet.disjunctive) {
                request.base = try self.baseWithout(facet.name, matches);
            }
        }

        // Requests with the same base are counted together.
        const done = try self.scratch.alloc(bool, requests.len);
        @memset(done, false);
        var forward_counts: []u32 = &.{};
        for (requests, 0..) |request, i| {
            if (done[i]) {
                continue;
            }
            const base = request.base;
            const strategy = self.pickCounting(base, requests[i..]);
            if (strategy == .forward) {
                if (forward_counts.len == 0) {
                    forward_counts = try self.scratch.alloc(u32, snapshot.slot_len);
                }
                @memset(forward_counts, 0);
                countForward(snapshot, base, forward_counts);
            }

            for (requests[i..], done[i..]) |r, *d| {
                if (r.base != base) {
                    continue;
                }
                d.* = true;
                switch (strategy) {
                    .cardinality => for (r.ids, r.counts) |id, *count| {
                        count.* = snapshot.set(id).count;
                    },
                    .zero => @memset(r.counts, 0),
                    .forward => for (r.ids, r.counts) |id, *count| {
                        count.* = forward_counts[id];
                    },
                    .sets => for (r.ids, r.counts) |id, *count| {
                        count.* = Set.intersectCount(snapshot.set(id), base);
                    },
                }
            }
        }

        for (q.facets, requests, result) |facet, request, *panel| {
            panel.* = .{
                .name = facet.name,
                .parent = facet.parent,
                .values = try self.values(arena, facet, request),
            };
        }
        return result;
    }

    // The matches as if there was no clause for this facet.
    fn baseWithout(self: *Exec, name: []const u8, matches: *const Set) !*const Set {
        for (self.bases.items) |base| {
            if (std.mem.eql(u8, base.name, name)) {
                return base.set;
            }
        }

        var set = matches;
        for (self.q.clauses) |clause| {
            if (std.mem.eql(u8, clause.name, name)) {
                set = try self.intersectClauses(name);
                break;
            }
        }
        try self.bases.append(self.scratch, .{ .name = name, .set = set });
        return set;
    }

    const Strategy = enum { cardinality, zero, forward, sets };

    // requests[0] and every other request with the same base
    fn pickCounting(self: *const Exec, base: *const Set, requests: []const Request) Strategy {
        const snapshot = self.snapshot;
        if (base == snapshot.all) {
            // every document matches
            return .cardinality;
        }
        if (base.count == 0) {
            return .zero;
        }
        switch (self.q.counting) {
            .forward => return .forward,
            .sets => return .sets,
            .auto => {},
        }

        // Rough costs, in tenths of a nanosecond.
        //   forward: each of the base's documents has the average number of
        //            sets, plus clearing the counters
        const per_doc = 10 + 10 * snapshot.forward.postings / @max(1, snapshot.all.count);
        const forward: u64 = base.count * per_doc + snapshot.slot_len / 2;

        //   sets: one intersection per value
        var sets: u64 = 0;
        for (requests) |request| {
            if (request.base != base) {
                continue;
            }
            for (request.ids) |id| {
                const set = snapshot.set(id);
                const smallest = @min(set.count, base.count);
                sets += if (set.kind == .array or base.kind == .array) 200 + smallest * 100 else 1500 + smallest * 2;
                if (sets > forward) {
                    return .forward;
                }
            }
        }
        return .sets;
    }

    fn countForward(snapshot: *const Snapshot, base: *const Set, counts: []u32) void {
        const Forward = Snapshot.Forward;
        const forward = snapshot.forward;

        var index: usize = std.math.maxInt(usize);
        var chunk: ?*const Forward.Chunk = null;

        var buf: [512]u32 = undefined;
        var it = base.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) {
                break;
            }
            for (docs) |doc| {
                if (doc >> Forward.chunk_bits != index) {
                    index = doc >> Forward.chunk_bits;
                    chunk = forward.chunk(index);
                }
                const ch = chunk orelse continue;
                for (ch.get(doc & (Forward.chunk_len - 1))) |id| {
                    counts[id] += 1;
                }
            }
        }
    }

    fn values(self: *Exec, arena: Allocator, facet: Facet, request: Request) ![]const Value {
        const limit: usize = if (facet.limit == 0) std.math.maxInt(usize) else facet.limit;

        var list: std.ArrayList(Value) = .empty;

        switch (facet.order) {
            .name => for (request.ids, request.counts) |id, count| {
                if (count < facet.min_count) {
                    continue;
                }
                if (list.items.len == limit) {
                    break;
                }
                try list.append(arena, self.makeValue(id, count));
            },
            .count => {
                // The count and the position (which is the name's rank), so
                // that the largest key is the highest count, then name.
                var keys: std.ArrayList(u64) = .empty;
                if (limit <= top_max) {
                    // Only the top few: kept sorted, largest first.
                    try keys.ensureTotalCapacity(self.scratch, limit);
                    for (request.counts, 0..) |count, i| {
                        if (count < facet.min_count) {
                            continue;
                        }
                        const key = countKey(count, i);
                        var pos = keys.items.len;
                        if (pos == limit) {
                            if (key < keys.items[pos - 1]) {
                                continue;
                            }
                            pos -= 1;
                        } else {
                            keys.items.len += 1;
                        }
                        while (pos != 0 and keys.items[pos - 1] < key) : (pos -= 1) {
                            keys.items[pos] = keys.items[pos - 1];
                        }
                        keys.items[pos] = key;
                    }
                } else {
                    for (request.counts, 0..) |count, i| {
                        if (count >= facet.min_count) {
                            try keys.append(self.scratch, countKey(count, i));
                        }
                    }
                    std.mem.sortUnstable(u64, keys.items, {}, std.sort.desc(u64));
                    keys.shrinkRetainingCapacity(@min(limit, keys.items.len));
                }

                try list.ensureTotalCapacity(arena, keys.items.len);
                for (keys.items) |key| {
                    const i = std.math.maxInt(u32) - @as(u32, @truncate(key));
                    list.appendAssumeCapacity(self.makeValue(request.ids[i], @intCast(key >> 32)));
                }
            },
        }
        return list.items;
    }

    // Asking for more than this many values by count sorts all of them.
    const top_max = 64;

    fn countKey(count: u32, position: usize) u64 {
        return @as(u64, count) << 32 | (std.math.maxInt(u32) - @as(u32, @intCast(position)));
    }

    fn makeValue(self: *const Exec, id: u32, count: u32) Value {
        const slot = self.snapshot.slots.get(id);
        return .{
            .count = count,
            .value = slot.set.?.facetValue(),
            .has_children = slot.children != null,
        };
    }
};
