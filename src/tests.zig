// Tests for the indexes and queries. Most of them compare what a Snapshot
// (and queries run against it) says with a naive model of the documents.
//
// `zig build test` runs these twice: with the real page/leaf/chunk sizes and
// with tiny ones (see tuning.zig), where a few hundred documents are enough to
// split, merge and share every structure.
//
// The fuzzer can drive the same model test (see -Dfuzz in build.zig):
//   zig build test --fuzz -Dfuzz
const std = @import("std");
const fdb = @import("facetdb");

const Query = @import("Query.zig");
const Sorted = @import("Sorted.zig");
const Snapshot = @import("Snapshot.zig");
const Transition = @import("Transition.zig");
const fts = @import("text.zig");
const expectSet = @import("Set.zig").expectSet;

const testing = @import("testing.zig");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Where the randomness comes from: a seed, or the fuzzer.
// ---------------------------------------------------------------------------
const Source = union(enum) {
    random: std.Random,
    smith: *std.testing.Smith,

    // 0..n-1
    fn below(self: Source, n: u32) u32 {
        return switch (self) {
            .random => |r| r.uintLessThan(u32, n),
            .smith => |s| s.valueRangeLessThan(u32, 0, n),
        };
    }

    fn chance(self: Source, percent: u32) bool {
        return self.below(100) < percent;
    }
};

// ---------------------------------------------------------------------------
// The facets documents can have, and the sets ("name\x00value", with every
// ancestor of a hierarchical value) that they expand to.
// ---------------------------------------------------------------------------
const max_keys = 128;
const Mask = std.StaticBitSet(max_keys);
const sort_fields = [_][]const u8{ "price", "rating" };
// fav.1 and fav.2 by prefix, recs by name
const isolated = [_][]const u8{ "fav.*", "recs" };
const test_schema: Snapshot.Schema = .{ .hierarchy_sep = sep, .sort_fields = &sort_fields, .isolated = &isolated };
const sep = '/';

const Universe = struct {
    arena: std.heap.ArenaAllocator,
    // what a document can be given
    raws: []Raw,
    // raws[groups[g].start..][0..groups[g].len] have the name facet_names[g]
    groups: [facet_names.len]Group,
    // every set name, sorted
    keys: [][]const u8,
    // the keys of isolated facets
    isolated_keys: Mask,

    const facet_names = [_][]const u8{ "store", "color", "cat", "tag", "brand", "fav.1", "fav.2", "recs" };
    // the facets that can be counted
    const counted = 5;

    const Raw = struct {
        name: []const u8,
        value: []const u8,
        // the keys it expands to
        mask: Mask,
    };

    const Group = struct {
        start: usize,
        len: usize,
    };

    fn init(allocator: Allocator) !Universe {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        var raws: std.ArrayList(Raw) = .empty;
        var groups: [facet_names.len]Group = undefined;

        const fixed = [_][]const []const u8{
            &.{ "us", "sg", "ca" },
            &.{ "red", "green", "blue", "black", "white" },
            &.{ "a", "a/b", "a/b/c", "a/b/d", "a/e", "f", "f/g", "h/i/j", "k" },
        };
        for (fixed, 0..) |values, g| {
            groups[g] = .{ .start = raws.items.len, .len = values.len };
            for (values) |value| {
                try raws.append(a, .{ .name = facet_names[g], .value = value, .mask = .empty });
            }
        }
        for ([_]usize{ 24, 60 }, 3..) |count, g| {
            groups[g] = .{ .start = raws.items.len, .len = count };
            for (0..count) |i| {
                const value = try std.fmt.allocPrint(a, "{c}{d:0>3}", .{ facet_names[g][0], i });
                try raws.append(a, .{ .name = facet_names[g], .value = value, .mask = .empty });
            }
        }
        const fixed_isolated = [_][]const []const u8{
            &.{ "x", "x/y", "z" },
            &.{ "x", "x/y", "z" },
            &.{ "r1", "r2" },
        };
        for (fixed_isolated, counted..) |values, g| {
            groups[g] = .{ .start = raws.items.len, .len = values.len };
            for (values) |value| {
                try raws.append(a, .{ .name = facet_names[g], .value = value, .mask = .empty });
            }
        }

        // name:a/b/c => name:a, name:a/b, name:a/b/c
        var keys: std.ArrayList([]const u8) = .empty;
        for (raws.items) |raw| {
            var end: usize = 0;
            while (end < raw.value.len) {
                end = std.mem.indexOfScalarPos(u8, raw.value, end + 1, sep) orelse raw.value.len;
                const key = try std.mem.concat(a, u8, &.{ raw.name, "\x00", raw.value[0..end] });
                for (keys.items) |existing| {
                    if (std.mem.eql(u8, existing, key)) break;
                } else try keys.append(a, key);
            }
        }
        std.mem.sortUnstable([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
        std.debug.assert(keys.items.len <= max_keys);

        var self: Universe = .{ .arena = arena, .raws = raws.items, .groups = groups, .keys = keys.items, .isolated_keys = .empty };
        for (self.keys, 0..) |key, k| {
            if (test_schema.isIsolatedKey(key)) self.isolated_keys.set(k);
        }
        for (self.raws) |*raw| {
            var end: usize = 0;
            while (end < raw.value.len) {
                end = std.mem.indexOfScalarPos(u8, raw.value, end + 1, sep) orelse raw.value.len;
                const key = try std.mem.concat(a, u8, &.{ raw.name, "\x00", raw.value[0..end] });
                raw.mask.set(self.keyIndex(key).?);
            }
        }
        self.arena = arena;
        return self;
    }

    fn deinit(self: *Universe) void {
        self.arena.deinit();
    }

    fn keyIndex(self: *const Universe, key: []const u8) ?usize {
        for (self.keys, 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) return i;
        }
        return null;
    }

    fn pick(self: *const Universe, src: Source, group: usize) usize {
        const g = self.groups[group];
        return g.start + src.below(@intCast(g.len));
    }
};

// ---------------------------------------------------------------------------
// The model: every document, naively.
// ---------------------------------------------------------------------------
const doc_slots = 360;

// The first 300 are dense, the rest are spread out.
fn docId(slot: usize) u32 {
    return @intCast(if (slot < 300) slot else 5000 + (slot - 300) * 37);
}

// slot => doc id. Raw ids are docId, mapped ones are whatever the database
// assigned (none for a slot without a document).
const Ids = [doc_slots]u32;

const raw_ids: Ids = blk: {
    var ids: Ids = undefined;
    for (&ids, 0..) |*id, slot| id.* = docId(slot);
    break :blk ids;
};

// A slot's key in the mapped id mode. Some have bytes that a C string or a
// length prefix could get wrong, and some are a prefix of another.
fn docKey(buf: []u8, slot: usize) []const u8 {
    return switch (slot % 5) {
        0 => std.fmt.bufPrint(buf, "\x00k{d}\x00", .{slot}),
        1 => std.fmt.bufPrint(buf, "{d}", .{slot}),
        2 => std.fmt.bufPrint(buf, "{d}\x00", .{slot}),
        else => std.fmt.bufPrint(buf, "doc-{d}-{s}", .{ slot, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }),
    } catch unreachable;
}

const ModelDoc = struct {
    exists: bool = false,
    mask: Mask = .empty,
    values: [sort_fields.len]f64 = @splat(Sorted.missing),
    // indexes into Universe.raws
    raws: [24]u8 = undefined,
    raw_len: u8 = 0,
    // 0 for none, see payloadText (only the database tests use it)
    payload: u32 = 0,

    fn add(self: *ModelDoc, u: *const Universe, raw: usize) void {
        self.raws[self.raw_len] = @intCast(raw);
        self.raw_len += 1;
        self.mask.setUnion(u.raws[raw].mask);
    }

    // removes the facet's raws: every one when raw is null
    fn removeWhere(self: *ModelDoc, u: *const Universe, name: []const u8, raw: ?usize) void {
        var len: u8 = 0;
        self.mask = .empty;
        for (self.raws[0..self.raw_len]) |r| {
            const matches = if (raw) |x| r == x else std.mem.eql(u8, u.raws[r].name, name);
            if (matches) continue;
            self.raws[len] = r;
            len += 1;
            self.mask.setUnion(u.raws[r].mask);
        }
        self.raw_len = len;
    }

    const prices = [_]f64{ -2, 0, 1.5, 3, 3, 10, 99.99, 1250 };

    fn random(src: Source, u: *const Universe) ModelDoc {
        var doc: ModelDoc = .{ .exists = true };
        // exactly one store
        doc.add(u, u.pick(src, 0));
        for ([_]u32{ 3, 3, 4, 2, 3, 3, 2 }, 1..) |max, group| {
            for (0..src.below(max)) |_| {
                doc.add(u, u.pick(src, group));
            }
        }
        if (src.chance(75)) {
            doc.values[0] = prices[src.below(prices.len)];
        }
        if (src.chance(50)) {
            doc.values[1] = @floatFromInt(src.below(5));
        }
        return doc;
    }
};

const Model = struct {
    docs: [doc_slots]ModelDoc = @splat(.{}),

    fn count(self: *const Model) usize {
        var n: usize = 0;
        for (self.docs) |doc| n += @intFromBool(doc.exists);
        return n;
    }

    // how many documents each key has
    fn keyCounts(self: *const Model) [max_keys]u32 {
        var counts: [max_keys]u32 = @splat(0);
        for (self.docs) |doc| {
            if (doc.exists == false) continue;
            var it = doc.mask.iterator(.{});
            while (it.next()) |k| counts[k] += 1;
        }
        return counts;
    }
};

const Change = struct {
    slot: usize,
    now: ?ModelDoc,
};

// A batch of changes: mostly small, sometimes most of the documents,
// sometimes all of them deleted.
fn randomChanges(src: Source, u: *const Universe, model: *const Model, buf: *[doc_slots]Change) []Change {
    const kind = src.below(100);
    var len: usize = 0;
    if (kind < 4) {
        for (model.docs, 0..) |doc, slot| {
            if (doc.exists) {
                buf[len] = .{ .slot = slot, .now = null };
                len += 1;
            }
        }
        return buf[0..len];
    }

    const wanted: usize = if (kind < 14) 40 + src.below(doc_slots - 40) else 1 + src.below(8);
    // a document can only be changed once per batch
    var used: std.StaticBitSet(doc_slots) = .empty;
    // clustering makes small sets dense enough to become bitmaps
    const cluster = src.chance(50);
    const base = src.below(doc_slots);
    for (0..wanted) |_| {
        const slot = if (cluster) (base + src.below(30)) % doc_slots else src.below(doc_slots);
        if (used.isSet(slot)) continue;
        used.set(slot);
        const delete = model.docs[slot].exists and src.chance(30);
        buf[len] = .{ .slot = slot, .now = if (delete) null else ModelDoc.random(src, u) };
        len += 1;
    }
    return buf[0..len];
}

// ---------------------------------------------------------------------------
// A Snapshot must be exactly what the model says.
// ---------------------------------------------------------------------------
fn verify(snapshot: *const Snapshot, model: *const Model, u: *const Universe, ids_: *const Ids) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // ---- sets ----
    const expected = try arena.alloc(std.ArrayList(u32), u.keys.len);
    @memset(expected, .empty);
    var all: std.ArrayList(u32) = .empty;
    var postings: u64 = 0;
    for (model.docs, 0..) |doc, slot| {
        if (doc.exists == false) continue;
        try all.append(arena, ids_[slot]);
        var it = doc.mask.iterator(.{});
        while (it.next()) |k| {
            try expected[k].append(arena, ids_[slot]);
            // isolated sets aren't in the forward index
            postings += @intFromBool(u.isolated_keys.isSet(k) == false);
        }
    }
    // in id order (mapped ids aren't in slot order)
    std.mem.sortUnstable(u32, all.items, {}, std.sort.asc(u32));
    for (expected) |list| std.mem.sortUnstable(u32, list.items, {}, std.sort.asc(u32));
    try expectSet(snapshot.all, all.items);
    try testing.expectEqual(all.items.len, snapshot.docCount());

    var names: usize = 0;
    // parent => its children's slot ids, in name order
    var parents: std.StringArrayHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    for (u.keys, expected) |key, docs| {
        if (docs.items.len == 0) {
            try testing.expectEqual(null, snapshot.find(key));
            continue;
        }
        names += 1;
        const id = snapshot.find(key) orelse return error.SetNotFound;
        const set = snapshot.set(id);
        try testing.expectEqual(key, set.name());
        try expectSet(set, docs.items);
        try testing.expectEqual(true, snapshot.get(key).? == set);

        const gop = try parents.getOrPut(arena, Transition.parentKey(key, sep));
        if (gop.found_existing == false) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, id);
    }

    // ---- children ----
    for (parents.keys(), parents.values()) |parent, children| {
        const id = snapshot.find(parent) orelse return error.ParentNotFound;
        try testing.expectEqualSlices(u32, children.items, snapshot.children(id));
        if (std.mem.indexOfScalar(u8, parent, 0) == null) {
            // a facet's own slot
            names += 1;
            try testing.expectEqual(parent, snapshot.set(id).name());
            try testing.expectEqual(0, snapshot.set(id).count);
        }
    }
    for (Universe.facet_names) |name| {
        if (parents.contains(name) == false) {
            try testing.expectEqual(null, snapshot.find(name));
        }
    }
    try testing.expectEqual(null, snapshot.find("nope"));
    try testing.expectEqual(null, snapshot.find("cat\x00nope"));

    // ---- slots and names ----
    try testing.expectEqual(names, snapshot.names.count);
    var live: usize = 0;
    var with_children: usize = 0;
    for (0..snapshot.slot_len) |id| {
        const slot = snapshot.slots.get(id);
        if (slot.set) |set| {
            live += 1;
            try testing.expectEqual(id, snapshot.find(set.name()).?);
        } else {
            try testing.expectEqual(null, slot.children);
        }
        with_children += @intFromBool(slot.children != null);
    }
    try testing.expectEqual(names, live);
    try testing.expectEqual(parents.count(), with_children);
    for (snapshot.slot_len..snapshot.slots.capacity()) |id| {
        try testing.expectEqual(null, snapshot.slots.get(id).set);
    }

    var in_shards: usize = 0;
    for (snapshot.names.shards) |maybe_shard| {
        const shard = maybe_shard orelse continue;
        try testing.expectEqual(true, shard.count != 0);
        in_shards += shard.count;
    }
    try testing.expectEqual(names, in_shards);
    try testing.expectEqual(true, snapshot.names.shards.len == 0 or std.math.isPowerOfTwo(snapshot.names.shards.len));

    // ---- forward ----
    for (model.docs, 0..) |doc, slot| {
        const ids = snapshot.forward.get(ids_[slot]);
        if (doc.exists == false) {
            try testing.expectEqual(0, ids.len);
            continue;
        }
        const counted = doc.mask.differenceWith(u.isolated_keys);
        try testing.expectEqual(counted.count(), ids.len);
        var it = counted.iterator(.{});
        while (it.next()) |k| {
            errdefer {
                std.debug.print("doc {d}: {s} ({d}) isn't in", .{ ids_[slot], u.keys[k], snapshot.find(u.keys[k]).? });
                for (ids) |id| std.debug.print(" {d}={s}", .{ id, if (snapshot.slots.get(id).set) |x| x.name() else "(none)" });
                std.debug.print(" gen={d}\n", .{snapshot.generation});
            }
            try testing.expectEqual(true, std.mem.indexOfScalar(u32, ids, snapshot.find(u.keys[k]).?) != null);
        }
    }
    try testing.expectEqual(0, snapshot.forward.get(docId(doc_slots - 1) + 1).len);
    try testing.expectEqual(0, snapshot.forward.get(std.math.maxInt(u32)).len);
    try testing.expectEqual(postings, snapshot.forward.postings);

    // ---- sorts ----
    try testing.expectEqual(sort_fields.len, snapshot.sorts.len);
    for (snapshot.sorts, 0..) |*sorted, field| {
        var entries: std.ArrayList(SortEntry) = .empty;
        for (model.docs, 0..) |doc, slot| {
            const value = if (doc.exists) doc.values[field] else Sorted.missing;
            try testing.expectEqual(@as(u64, @bitCast(value)), @as(u64, @bitCast(sorted.get(ids_[slot]))));
            if (Sorted.isMissing(value) == false) {
                try entries.append(arena, .{ .value = value, .doc = ids_[slot] });
            }
        }
        std.mem.sortUnstable(SortEntry, entries.items, false, SortEntry.before);
        try testing.expectEqual(entries.items.len, sorted.count);
        try testing.expectEqual(true, Sorted.isMissing(sorted.get(std.math.maxInt(u32))));

        var n: usize = 0;
        for (sorted.leaves) |leaf| {
            try testing.expectEqual(true, leaf.len != 0 and leaf.len <= Sorted.Leaf.capacity);
            for (leaf.slice()) |doc| {
                try testing.expectEqual(true, n < entries.items.len);
                try testing.expectEqual(entries.items[n].doc, doc);
                n += 1;
            }
        }
        try testing.expectEqual(entries.items.len, n);
    }
}

// Every slot id is either used or waiting to be reused.
fn expectNoLostSlots(snapshot: *const Snapshot, state: *const Transition.State) !void {
    try testing.expectEqual(snapshot.slot_len, snapshot.names.count + state.free.items.len);
}

const SortEntry = struct {
    value: f64,
    doc: u32,
    slot: usize = 0,

    // Without a value is last, by id. Descending is the exact reverse of
    // ascending for the ones with a value.
    fn before(desc: bool, a: SortEntry, b: SortEntry) bool {
        const a_missing = Sorted.isMissing(a.value);
        const b_missing = Sorted.isMissing(b.value);
        if (a_missing != b_missing) return b_missing;
        if (a_missing) return a.doc < b.doc;
        if (a.value != b.value) return (a.value < b.value) != desc;
        return (a.doc < b.doc) != desc;
    }
};

// ---------------------------------------------------------------------------
// Queries: random ones, checked against the model.
// ---------------------------------------------------------------------------
fn randomQuery(src: Source, u: *const Universe, arena: Allocator) !Query {
    const names = Universe.facet_names;
    const parents = [_][]const u8{ "", "", "a", "a/b", "f", "h", "h/i", "a/b/c", "nope" };

    const clauses = try arena.alloc(Query.Clause, src.below(4));
    for (clauses) |*clause| {
        if (src.chance(5)) {
            clause.* = .{ .name = "nope", .values = &.{"x"} };
            continue;
        }
        const group = src.below(names.len);
        const values = try arena.alloc([]const u8, src.below(4));
        for (values) |*value| {
            value.* = if (src.chance(8)) "zzz" else if (group == 2 and src.chance(30))
                parents[2 + src.below(5)]
            else
                u.raws[u.pick(src, group)].value;
        }
        clause.* = .{ .name = names[group], .values = values };
    }

    const facets = try arena.alloc(Query.Facet, src.below(4));
    for (facets) |*facet| {
        // rarely an isolated one, which fails the query
        const group = if (src.chance(3)) src.below(names.len) else src.below(Universe.counted);
        facet.* = .{
            .name = if (src.chance(4)) "nope" else names[group],
            .parent = if (group == 2) parents[src.below(parents.len)] else if (src.chance(5)) "nope" else "",
            .order = if (src.chance(50)) .name else .count,
            .limit = if (src.chance(50)) 0 else src.below(6),
            .min_count = src.below(3),
            .disjunctive = src.chance(70),
        };
    }

    return .{
        .clauses = clauses,
        .facets = facets,
        .sort = switch (src.below(3)) {
            0 => null,
            1 => .{ .field = "price", .desc = src.chance(50) },
            else => .{ .field = "rating", .desc = src.chance(50) },
        },
        .offset = if (src.chance(10)) src.below(400) else src.below(12),
        .limit = if (src.chance(10)) 1000 else src.below(15),
        .counting = switch (src.below(3)) {
            0 => .auto,
            1 => .forward,
            else => .sets,
        },
        .sorting = switch (src.below(3)) {
            0 => .auto,
            1 => .walk,
            else => .gather,
        },
    };
}

fn hasIsolatedFacet(q: Query) bool {
    for (q.facets) |facet| {
        if (test_schema.isIsolated(facet.name)) return true;
    }
    return false;
}

// Whether the document matches every clause, ignoring the ones for `without`.
fn matchesClauses(u: *const Universe, doc: ModelDoc, clauses: []const Query.Clause, without: ?[]const u8) !bool {
    if (doc.exists == false) return false;
    var buf: [64]u8 = undefined;
    for (clauses) |clause| {
        if (without) |name| {
            if (std.mem.eql(u8, name, clause.name)) continue;
        }
        var any = false;
        for (clause.values) |value| {
            const key = try std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ clause.name, value });
            const k = u.keyIndex(key) orelse continue;
            any = any or doc.mask.isSet(k);
        }
        if (any == false) return false;
    }
    return true;
}

fn checkQuery(q: Query, result: *const Query.Result, model: *const Model, u: *const Universe, ids_: *const Ids) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // ---- documents ----
    var matches: std.ArrayList(SortEntry) = .empty;
    const field: ?usize = if (q.sort) |sort| (if (std.mem.eql(u8, sort.field, "price")) 0 else 1) else null;
    for (model.docs, 0..) |doc, slot| {
        if (try matchesClauses(u, doc, q.clauses, null)) {
            // without a sort, it's by id
            const value: f64 = if (field) |f| doc.values[f] else 0;
            try matches.append(arena, .{ .doc = ids_[slot], .value = value, .slot = slot });
        }
    }
    try testing.expectEqual(matches.items.len, result.total);

    std.mem.sortUnstable(SortEntry, matches.items, if (q.sort) |sort| sort.desc else false, SortEntry.before);
    const start = @min(q.offset, matches.items.len);
    const end = @min(start + q.limit, matches.items.len);
    try testing.expectEqual(end - start, result.docs.len);
    for (matches.items[start..end], result.docs) |entry, doc| {
        try testing.expectEqual(entry.doc, doc);
    }
    if (result.keys.len != 0) {
        try testing.expectEqual(result.docs.len, result.keys.len);
        var buf: [64]u8 = undefined;
        for (matches.items[start..end], result.keys) |entry, key| {
            try testing.expectEqual(docKey(&buf, entry.slot), key);
        }
    }

    // ---- facets ----
    const totals = model.keyCounts();
    try testing.expectEqual(q.facets.len, result.facets.len);
    var buf: [64]u8 = undefined;
    for (q.facets, result.facets) |facet, panel| {
        try testing.expectEqual(facet.name, panel.name);
        try testing.expectEqual(facet.parent, panel.parent);

        const parent = if (facet.parent.len == 0)
            facet.name
        else
            try std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ facet.name, facet.parent });

        var values: std.ArrayList(Query.Value) = .empty;
        // in key order, which is name order
        for (u.keys, 0..) |key, k| {
            if (totals[k] == 0 or std.mem.eql(u8, Transition.parentKey(key, sep), parent) == false) continue;

            var count: u32 = 0;
            for (model.docs) |doc| {
                if (doc.mask.isSet(k) and try matchesClauses(u, doc, q.clauses, if (facet.disjunctive) facet.name else null)) {
                    count += 1;
                }
            }
            if (count < facet.min_count) continue;

            var has_children = false;
            for (u.keys, 0..) |other, o| {
                if (totals[o] != 0 and std.mem.eql(u8, Transition.parentKey(other, sep), key)) has_children = true;
            }
            try values.append(arena, .{
                .value = key[std.mem.indexOfScalar(u8, key, 0).? + 1 ..],
                .count = count,
                .has_children = has_children,
            });
        }
        if (facet.order == .count) {
            // stable: equal counts stay in name order
            std.mem.sort(Query.Value, values.items, {}, struct {
                fn lessThan(_: void, a: Query.Value, b: Query.Value) bool {
                    return a.count > b.count;
                }
            }.lessThan);
        }
        const len = if (facet.limit == 0) values.items.len else @min(facet.limit, values.items.len);

        try testing.expectEqual(len, panel.values.len);
        for (values.items[0..len], panel.values) |want, got| {
            try testing.expectEqual(want.value, got.value);
            try testing.expectEqual(want.count, got.count);
            try testing.expectEqual(want.has_children, got.has_children);
        }
    }
}

// ---------------------------------------------------------------------------
// The indexes without storage: a model, the current Snapshot and what's
// needed to build the next one.
// ---------------------------------------------------------------------------
const Harness = struct {
    allocator: Allocator,
    u: *const Universe,
    schema: Snapshot.Schema,
    state: Transition.State,
    current: Snapshot.Current,
    model: Model,

    // In place: snapshots point to state.
    fn init(self: *Harness, allocator: Allocator, u: *const Universe) !void {
        self.* = .{
            .u = u,
            .model = .{},
            .allocator = allocator,
            .current = undefined,
            .state = .init(allocator),
            .schema = test_schema,
        };
        errdefer self.state.deinit();
        self.current = .init(try Snapshot.initEmpty(&self.state.pool, &self.schema));
    }

    fn deinit(self: *Harness) void {
        self.current.get().destroy();
        self.state.deinit();
    }

    fn toDoc(self: *const Harness, arena: Allocator, doc: *const ModelDoc) !?Transition.Doc {
        if (doc.exists == false) return null;
        const keys = try arena.alloc([]const u8, doc.mask.count());
        var it = doc.mask.iterator(.{});
        var n: usize = 0;
        while (it.next()) |k| : (n += 1) {
            keys[n] = self.u.keys[k];
        }
        return .{ .keys = keys, .values = &doc.values };
    }

    // A document that's only added or removed can have its keys in any
    // order, with duplicates (see Transition.Doc): reversed, then the first
    // half again.
    fn scramble(arena: Allocator, doc: ?Transition.Doc) !?Transition.Doc {
        var d = doc orelse return null;
        const n = d.keys.len;
        const keys = try arena.alloc([]const u8, n + n / 2);
        for (d.keys, 0..) |key, i| {
            keys[n - 1 - i] = key;
        }
        @memcpy(keys[n..], d.keys[0 .. n / 2]);
        d.keys = keys;
        return d;
    }

    const Outcome = enum { commit, abort };

    // Builds the next generation. The model only changes if it's committed.
    fn apply(self: *Harness, changes: []const Change, outcome: Outcome) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        var transition: Transition = try .init(self.allocator, &self.schema, &self.state, self.current.get());
        defer transition.deinit();

        const none: ModelDoc = .{};
        for (changes) |change| {
            var was = try self.toDoc(arena.allocator(), &self.model.docs[change.slot]);
            var now = try self.toDoc(arena.allocator(), if (change.now) |*doc| doc else &none);
            if (was == null) {
                now = try scramble(arena.allocator(), now);
            } else if (now == null) {
                was = try scramble(arena.allocator(), was);
            }
            try transition.change(docId(change.slot), was, now);
        }
        if (transition.isEmpty()) {
            return;
        }
        try transition.finish();
        if (outcome == .abort) {
            return;
        }
        self.current.publish(transition.commit());
        for (changes) |change| {
            self.model.docs[change.slot] = change.now orelse .{};
        }
    }

    fn query(self: *Harness, allocator: Allocator, q: Query) !Query.Result {
        const snapshot = self.current.acquire();
        errdefer snapshot.release();
        return q.run(allocator, snapshot, &self.schema);
    }
};

const Held = struct {
    snapshot: *Snapshot,
    model: Model,
};

// The heart of it: random batches of changes (committed, aborted, or failed
// by running out of memory at a random point), each followed by a full check
// of the snapshot and by random queries. Old generations are held on to,
// and checked again later, while newer ones are built.
fn runModel(src: Source, steps: usize) !void {
    var u: Universe = try .init(testing.allocator);
    defer u.deinit();

    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const never = std.math.maxInt(usize);

    var harness: Harness = undefined;
    try harness.init(failing.allocator(), &u);
    defer harness.deinit();

    var held: std.ArrayList(Held) = .empty;
    defer {
        for (held.items) |h| h.snapshot.release();
        held.deinit(testing.allocator);
    }

    var buf: [doc_slots]Change = undefined;
    for (0..steps) |_| {
        const changes = randomChanges(src, &u, &harness.model, &buf);
        const generation = harness.current.get().generation;

        const kind = src.below(100);
        if (kind < 10) {
            try harness.apply(changes, .abort);
            try testing.expectEqual(generation, harness.current.get().generation);
        } else if (kind < 30) {
            failing.fail_index = failing.alloc_index + src.below(80);
            defer failing.fail_index = never;
            harness.apply(changes, .commit) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(generation, harness.current.get().generation);
            };
        } else {
            try harness.apply(changes, .commit);
        }
        try verify(harness.current.get(), &harness.model, &u, &raw_ids);
        try expectNoLostSlots(harness.current.get(), &harness.state);

        for (0..3) |_| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const q = try randomQuery(src, &u, arena.allocator());
            if (hasIsolatedFacet(q)) {
                try testing.expectError(error.IsolatedFacet, harness.query(testing.allocator, q));
                continue;
            }

            if (src.chance(15)) {
                failing.fail_index = failing.alloc_index + src.below(12);
                defer failing.fail_index = never;
                var result = harness.query(failing.allocator(), q) catch |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    continue;
                };
                result.deinit();
                continue;
            }

            var result = try harness.query(testing.allocator, q);
            defer result.deinit();
            try checkQuery(q, &result, &harness.model, &u, &raw_ids);
        }

        // old generations stay exactly as they were
        if (src.chance(25)) {
            try held.append(testing.allocator, .{ .snapshot = harness.current.acquire(), .model = harness.model });
        }
        if (held.items.len != 0 and (held.items.len > 4 or src.chance(20))) {
            const h = held.swapRemove(src.below(@intCast(held.items.len)));
            defer h.snapshot.release();
            try verify(h.snapshot, &h.model, &u, &raw_ids);
        }
    }
}

// More seeds: TEST_SEEDS=5000 zig build test -Doptimize=ReleaseSafe
test "model: random seeds" {
    const seeds = if (std.testing.environ.getPosix("TEST_SEEDS")) |v| try std.fmt.parseInt(u32, v, 10) else 40;
    var prng: std.Random.DefaultPrng = .init(0);
    for (0..seeds) |seed| {
        errdefer std.debug.print("seed: {d}\n", .{seed});
        prng.seed(seed);
        try runModel(.{ .random = prng.random() }, 20);
    }
}

fn fuzzModel(_: void, smith: *std.testing.Smith) !void {
    const src: Source = .{ .smith = smith };
    try runModel(src, 1 + src.below(30));
}

test "model: fuzz" {
    try std.testing.fuzz({}, fuzzModel, .{});
}

// ---------------------------------------------------------------------------
// Queries while generations are being replaced.
// ---------------------------------------------------------------------------
const Reader = struct {
    harness: *Harness,
    stop: *std.atomic.Value(bool),
    queries: std.atomic.Value(usize) = .init(0),
    failed: bool = false,

    fn run(self: *Reader) void {
        self.loop() catch {
            self.failed = true;
        };
    }

    fn loop(self: *Reader) !void {
        while (self.stop.load(.acquire) == false) : (_ = self.queries.fetchAdd(1, .monotonic)) {
            var result = try self.harness.query(testing.allocator, .{
                .facets = &.{.{ .name = "store" }},
                .sort = .{ .field = "price" },
                .limit = 20,
            });
            defer result.deinit();

            // Every document has exactly one store. This only holds if the
            // sets and the total are from the same generation.
            var sum: u64 = 0;
            for (result.facets[0].values) |value| {
                const key_buf = try std.fmt.allocPrint(testing.allocator, "store\x00{s}", .{value.value});
                defer testing.allocator.free(key_buf);
                try testing.expectEqual(value.count, result.snapshot.get(key_buf).?.count);
                sum += value.count;
            }
            try testing.expectEqual(result.total, sum);

            const prices = &result.snapshot.sorts[0];
            for (result.docs[0..result.docs.len -| 1], result.docs[@min(1, result.docs.len)..]) |a, b| {
                try testing.expectEqual(true, SortEntry.before(false, .{ .value = prices.get(a), .doc = a }, .{ .value = prices.get(b), .doc = b }));
            }

            var filtered = try self.harness.query(testing.allocator, .{
                .clauses = &.{.{ .name = "store", .values = &.{ "us", "sg" } }},
                .facets = &.{.{ .name = "store", .disjunctive = false }},
                .counting = .forward,
            });
            defer filtered.deinit();
            sum = 0;
            for (filtered.facets[0].values) |value| sum += value.count;
            try testing.expectEqual(filtered.total, sum);
        }
    }
};

test "concurrent queries and updates" {
    var u: Universe = try .init(testing.allocator);
    defer u.deinit();

    var harness: Harness = undefined;
    try harness.init(testing.allocator, &u);
    defer harness.deinit();

    var stop: std.atomic.Value(bool) = .init(false);
    var readers: [4]Reader = @splat(.{ .harness = &harness, .stop = &stop });
    var threads: [readers.len]std.Thread = undefined;
    for (&threads, &readers) |*thread, *reader| {
        thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
    }

    var prng: std.Random.DefaultPrng = .init(99);
    const src: Source = .{ .random = prng.random() };
    var buf: [doc_slots]Change = undefined;
    var generations: usize = 0;
    // until every reader ran plenty of queries, against plenty of
    // generations
    while (true) : (generations += 1) {
        harness.apply(randomChanges(src, &u, &harness.model, &buf), .commit) catch |err| {
            stop.store(true, .release);
            for (threads) |thread| thread.join();
            return err;
        };
        if (generations < 400) continue;
        for (&readers) |*reader| {
            if (reader.queries.load(.monotonic) < 200 and reader.failed == false) break;
        } else break;
    }

    stop.store(true, .release);
    for (threads) |thread| thread.join();
    for (readers) |reader| {
        try testing.expectEqual(false, reader.failed);
    }
    try verify(harness.current.get(), &harness.model, &u, &raw_ids);
}

// ---------------------------------------------------------------------------
// Through the Database: storage, pending changes, reloading from disk.
// ---------------------------------------------------------------------------
const TestDb = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    db: *fdb.Database,
    id_mode: fdb.IdMode,
    closed: bool = false,

    const config_sort_fields = sort_fields;

    fn init() !TestDb {
        return initMode(.raw);
    }

    fn initMode(id_mode: fdb.IdMode) !TestDb {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/db", .{tmp.sub_path}, 0);
        errdefer testing.allocator.free(path);
        return .{ .tmp = tmp, .path = path, .id_mode = id_mode, .db = try open(path, id_mode) };
    }

    fn open(path: [:0]const u8, id_mode: fdb.IdMode) !*fdb.Database {
        return fdb.Database.init(testing.io, testing.allocator, .{
            .db_path = path,
            .hierarchy_sep = sep,
            .sort_fields = &sort_fields,
            .isolated = &isolated,
            .id_mode = id_mode,
            .payload_mode = .json_checked,
        });
    }

    fn reopen(self: *TestDb) !void {
        self.close();
        self.set(try open(self.path, self.id_mode));
    }

    // A test that reopens it another way closes it, then sets the new one:
    // if that fails, deinit mustn't close it again.
    fn close(self: *TestDb) void {
        self.db.deinit();
        self.closed = true;
    }

    fn set(self: *TestDb, db: *fdb.Database) void {
        self.db = db;
        self.closed = false;
    }

    fn deinit(self: *TestDb) void {
        if (self.closed == false) self.db.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    // "name:value" pairs
    fn insert(self: *TestDb, id: u32, facets: []const []const u8) !void {
        var list: [16]fdb.Facet = undefined;
        for (facets, list[0..facets.len]) |facet, *f| {
            const colon = std.mem.indexOfScalar(u8, facet, ':').?;
            f.* = toFacet(facet[0..colon], facet[colon + 1 ..]);
        }
        try self.db.insertDocument(id, .{ .len = @intCast(facets.len), .ptr = &list }, null);
    }

    // insert, in the mapped id mode
    fn insertKeyed(self: *TestDb, key: []const u8, facets: []const []const u8) !void {
        var list: [16]fdb.Facet = undefined;
        for (facets, list[0..facets.len]) |facet, *f| {
            const colon = std.mem.indexOfScalar(u8, facet, ':').?;
            f.* = toFacet(facet[0..colon], facet[colon + 1 ..]);
        }
        try self.db.insertKeyed(key, .{ .len = @intCast(facets.len), .ptr = &list }, null);
    }
};

// A model document's payload: JSON, sometimes big enough to span SQLite
// pages.
fn payloadText(buf: *[payload_buf_len]u8, n: u32) ?[]const u8 {
    if (n == 0) {
        return null;
    }
    const pad: usize = if (n % 10 == 0) 3000 + n % 1000 else n % 7;
    return std.fmt.bufPrint(buf, "{{\"p\":{d},\"s\":\"{s}\"}}", .{ n, padding[0..pad] }) catch unreachable;
}

const padding: [4000]u8 = @splat('x');

const payload_buf_len = 4096;

fn randomPayload(src: Source) u32 {
    return if (src.chance(70)) 1 + src.below(100_000) else 0;
}

// What a model slot's document is queued as, in either id mode.
fn queueInsert(db: *fdb.Database, slot: usize, facets: fdb.Facets, payload: ?[]const u8) !void {
    var buf: [64]u8 = undefined;
    return switch (db.idMode()) {
        .raw => db.insertDocument(docId(slot), facets, payload),
        .mapped => db.insertKeyed(docKey(&buf, slot), facets, payload),
    };
}

fn queueDelete(db: *fdb.Database, slot: usize) !void {
    var buf: [64]u8 = undefined;
    return switch (db.idMode()) {
        .raw => db.deleteDocument(docId(slot)),
        .mapped => db.deleteKeyed(docKey(&buf, slot)),
    };
}

fn queuePatch(db: *fdb.Database, slot: usize, add: fdb.Facets, remove: fdb.Facets, payload: ?[]const u8) !void {
    var buf: [64]u8 = undefined;
    return switch (db.idMode()) {
        .raw => db.patchDocument(docId(slot), add, remove, payload),
        .mapped => db.patchKeyed(docKey(&buf, slot), add, remove, payload),
    };
}

// The doc ids the database gave the model's documents. Every key must be a
// slot's with a document, every such slot must have one, and every doc id
// below doc_len is either used or waiting to be reused.
fn mappedIds(snapshot: *const Snapshot, state: *const Transition.State, model: *const Model) !Ids {
    var slots: std.StringHashMapUnmanaged(usize) = .empty;
    defer slots.deinit(testing.allocator);
    var bufs: [doc_slots][64]u8 = undefined;
    for (0..doc_slots) |slot| {
        try slots.put(testing.allocator, docKey(&bufs[slot], slot), slot);
    }

    var ids: Ids = @splat(Snapshot.none);
    var live: usize = 0;
    for (0..snapshot.doc_len) |id| {
        const key = snapshot.docKey(@intCast(id)) orelse continue;
        const slot = slots.get(key) orelse return error.UnknownKey;
        try testing.expectEqual(Snapshot.none, ids[slot]);
        ids[slot] = @intCast(id);
        live += 1;
    }
    for (snapshot.doc_len..snapshot.keys.capacity()) |id| {
        try testing.expectEqual(null, snapshot.docKey(@intCast(id)));
    }
    for (model.docs, ids) |doc, id| {
        try testing.expectEqual(doc.exists, id != Snapshot.none);
    }

    try testing.expectEqual(snapshot.doc_len, live + state.doc_free.items.len);
    for (state.doc_free.items) |id| {
        try testing.expectEqual(true, id < snapshot.doc_len);
        try testing.expectEqual(null, snapshot.docKey(id));
    }
    return ids;
}

fn toFacet(name: []const u8, value: []const u8) fdb.Facet {
    return .{
        .name = .{ .len = @intCast(name.len), .ptr = name.ptr },
        .value = .{ .len = @intCast(value.len), .ptr = value.ptr },
    };
}

fn insertModelDoc(db: *fdb.Database, src: Source, u: *const Universe, slot: usize, doc: *const ModelDoc) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var facets: std.ArrayList(fdb.Facet) = .empty;
    for (doc.raws[0..doc.raw_len]) |r| {
        const raw = u.raws[r];
        var value = raw.value;
        if (src.chance(20)) {
            // empty segments are skipped: /a//b/ is a/b
            const doubled = try std.mem.replaceOwned(u8, arena.allocator(), value, "/", "//");
            value = try std.fmt.allocPrint(arena.allocator(), "/{s}/", .{doubled});
        }
        try facets.append(arena.allocator(), toFacet(raw.name, value));
    }
    for (doc.values, sort_fields) |value, name| {
        if (Sorted.isMissing(value) == false) {
            const text = try std.fmt.allocPrint(arena.allocator(), "{d}", .{value});
            try facets.append(arena.allocator(), toFacet(name, text));
        }
    }
    var payload_buf: [payload_buf_len]u8 = undefined;
    // an empty payload is none, like null
    const payload = payloadText(&payload_buf, doc.payload) orelse if (src.chance(50)) @as(?[]const u8, "") else null;
    try queueInsert(db, slot, .{ .len = @intCast(facets.items.len), .ptr = facets.items.ptr }, payload);
}

// Applies a random patch to the model's document and queues it.
fn randomPatch(db: *fdb.Database, src: Source, u: *const Universe, doc: *ModelDoc, slot: usize) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var adds: std.ArrayList(fdb.Facet) = .empty;
    var removes: std.ArrayList(fdb.Facet) = .empty;
    if (doc.exists == false) {
        doc.* = .{};
    }

    for (0..src.below(3)) |_| {
        if (src.chance(15)) {
            // every value of a facet
            const g = src.below(Universe.facet_names.len);
            try removes.append(arena, toFacet(Universe.facet_names[g], ""));
            doc.removeWhere(u, Universe.facet_names[g], null);
            continue;
        }
        // usually one it has
        const raw = if (doc.raw_len != 0 and src.chance(70)) doc.raws[src.below(doc.raw_len)] else u.pick(src, src.below(Universe.facet_names.len));
        try removes.append(arena, toFacet(u.raws[raw].name, try oddValue(arena, src, u.raws[raw].value)));
        doc.removeWhere(u, u.raws[raw].name, raw);
    }
    for (0..src.below(4)) |_| {
        const raw = u.pick(src, src.below(Universe.facet_names.len));
        try adds.append(arena, toFacet(u.raws[raw].name, try oddValue(arena, src, u.raws[raw].value)));
        for (doc.raws[0..doc.raw_len]) |r| {
            if (r == raw) break;
        } else if (doc.raw_len < doc.raws.len) {
            doc.add(u, raw);
        } else {
            // the model is full
            _ = adds.pop();
        }
    }
    for (sort_fields, 0..) |name, i| {
        if (src.chance(20)) {
            try removes.append(arena, toFacet(name, ""));
            doc.values[i] = Sorted.missing;
        }
        if (src.chance(20)) {
            const value = ModelDoc.prices[src.below(ModelDoc.prices.len)];
            try adds.append(arena, toFacet(name, try std.fmt.allocPrint(arena, "{d}", .{value})));
            doc.values[i] = value;
        }
    }

    // kept, set or removed
    var payload_buf: [payload_buf_len]u8 = undefined;
    var payload: ?[]const u8 = null;
    const kind = src.below(100);
    if (kind < 25) {
        doc.payload = randomPayload(src);
        payload = payloadText(&payload_buf, doc.payload) orelse "";
    } else if (kind < 35) {
        doc.payload = 0;
        payload = "";
    }

    doc.exists = doc.raw_len != 0;
    for (doc.values) |v| {
        doc.exists = doc.exists or Sorted.isMissing(v) == false;
    }
    if (doc.exists == false) {
        // its payload goes with it
        doc.* = .{};
    }

    try queuePatch(
        db,
        slot,
        .{ .len = @intCast(adds.items.len), .ptr = adds.items.ptr },
        .{ .len = @intCast(removes.items.len), .ptr = removes.items.ptr },
        payload,
    );
}

// empty segments are skipped: /a//b/ is a/b
fn oddValue(arena: Allocator, src: Source, value: []const u8) ![]const u8 {
    if (src.chance(80)) {
        return value;
    }
    const doubled = try std.mem.replaceOwned(u8, arena, value, "/", "//");
    return std.fmt.allocPrint(arena, "/{s}/", .{doubled});
}

test "database: random updates and reloads against a model" {
    try runDatabaseModel(.raw);
}

test "database: random updates and reloads against a model, mapped ids" {
    try runDatabaseModel(.mapped);
}

fn runDatabaseModel(id_mode: fdb.IdMode) !void {
    var u: Universe = try .init(testing.allocator);
    defer u.deinit();

    var t: TestDb = try .initMode(id_mode);
    defer t.deinit();

    var prng: std.Random.DefaultPrng = .init(7);
    const src: Source = .{ .random = prng.random() };

    var model: Model = .{};
    var buf: [doc_slots]Change = undefined;
    for (0..40) |step| {
        for (randomChanges(src, &u, &model, &buf)) |change| {
            var now = change.now;
            if (now) |*doc| {
                doc.payload = randomPayload(src);
                try insertModelDoc(t.db, src, &u, change.slot, doc);
            } else {
                try queueDelete(t.db, change.slot);
            }
            model.docs[change.slot] = now orelse .{};
        }

        // patches, on documents that may have just been changed
        for (0..src.below(30)) |_| {
            const slot = src.below(doc_slots);
            try randomPatch(t.db, src, &u, &model.docs[slot], slot);
        }

        // nothing is visible until update
        if (step % 3 != 0) {
            try t.db.update();
        } else if (step % 2 == 0) {
            // what's pending survives a restart
            try t.reopen();
            try t.db.update();
        } else {
            try t.db.update();
            try t.reopen();
        }
        const snapshot = t.db.current.get();
        const ids = switch (id_mode) {
            .raw => raw_ids,
            .mapped => try mappedIds(snapshot, &t.db.builder.state, &model),
        };
        try verify(snapshot, &model, &u, &ids);
        try checkPayloads(t.db, &model, &ids);
        try expectNoLostSlots(snapshot, &t.db.builder.state);
        if (id_mode == .mapped) {
            // ids are reused: never more than there have been documents at once
            try testing.expectEqual(true, snapshot.doc_len <= doc_slots);
        }

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (0..5) |_| {
            const q = try randomQuery(src, &u, arena.allocator());
            if (hasIsolatedFacet(q)) {
                try testing.expectError(error.IsolatedFacet, t.db.query(testing.allocator, q));
                continue;
            }
            var result = try t.db.query(testing.allocator, q);
            defer result.deinit();
            try checkQuery(q, &result, &model, &u, &ids);
        }
    }
}

// Every document's payload is the model's, as structs and as JSON, which
// has everything the structs do.
fn checkPayloads(db: *fdb.Database, model: *const Model, ids: *const Ids) !void {
    var slots: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer slots.deinit(testing.allocator);
    for (ids, model.docs, 0..) |id, doc, slot| {
        if (doc.exists) try slots.put(testing.allocator, id, slot);
    }

    for ([_]Query.Results{ .payloads, .ids }) |results| {
        var result = try db.query(testing.allocator, .{
            .limit = doc_slots,
            .results = results,
            .format = .json,
            .facets = &.{ .{ .name = "store" }, .{ .name = "cat", .order = .count, .limit = 3 } },
        });
        defer result.deinit();
        try testing.expectEqual(model.count(), result.docs.len);

        var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();

        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.json, .{});
        const object = parsed.object;
        try testing.expectEqual(@as(i64, result.total), object.get("total").?.integer);
        try testing.expectEqual(@as(i64, @intCast(result.generation)), object.get("generation").?.integer);
        try testing.expectEqual(result.partial, object.get("partial").?.bool);
        const json_results = object.get("results").?.array.items;
        try testing.expectEqual(result.docs.len, json_results.len);

        for (result.docs, 0..) |doc, i| {
            const slot = slots.get(doc).?;
            switch (results) {
                .payloads => {
                    var buf: [payload_buf_len]u8 = undefined;
                    const want = payloadText(&buf, model.docs[slot].payload);
                    const got = result.payloads[i];
                    if (want) |w| {
                        try testing.expectEqual(w, got.?);
                        const p = json_results[i].object;
                        try testing.expectEqual(@as(i64, model.docs[slot].payload), p.get("p").?.integer);
                    } else {
                        try testing.expectEqual(null, got);
                        try testing.expectEqual(true, json_results[i] == .null);
                    }
                },
                .ids => switch (db.idMode()) {
                    .raw => try testing.expectEqual(@as(i64, doc), json_results[i].integer),
                    .mapped => {
                        // keys aren't all UTF-8, so compare what JSON makes of them
                        var key: std.ArrayList(u8) = .empty;
                        try @import("json.zig").writeString(arena, &key, result.keys[i]);
                        const decoded = try std.json.parseFromSliceLeaky([]const u8, arena, key.items, .{});
                        try testing.expectEqual(decoded, json_results[i].string);
                    },
                },
            }
        }

        const facets = object.get("facets").?.array.items;
        try testing.expectEqual(result.facets.len, facets.len);
        for (result.facets, facets) |panel, f| {
            try testing.expectEqual(panel.name, f.object.get("name").?.string);
            try testing.expectEqual(panel.parent, f.object.get("parent").?.string);
            const values = f.object.get("values").?.array.items;
            try testing.expectEqual(panel.values.len, values.len);
            for (panel.values, values) |want, got| {
                try testing.expectEqual(want.value, got.object.get("value").?.string);
                try testing.expectEqual(@as(i64, want.count), got.object.get("count").?.integer);
                try testing.expectEqual(want.has_children, got.object.get("has_children").?.bool);
            }
        }
    }
}

fn expectValues(expected: []const struct { []const u8, u32 }, panel: Query.Panel) !void {
    errdefer for (panel.values) |value| {
        std.debug.print("  {s} => {d}\n", .{ value.value, value.count });
    };
    try testing.expectEqual(expected.len, panel.values.len);
    for (expected, panel.values) |want, got| {
        try testing.expectEqual(want[0], got.value);
        try testing.expectEqual(want[1], got.count);
    }
}

test "database: a store" {
    var t: TestDb = try .init();
    defer t.deinit();
    const db = t.db;

    // A product is only in the stores it can be sold in.
    try t.insert(1, &.{ "store:us", "store:sg", "category:tea/green", "brand:acme", "price:12.5", "rating:4" });
    try t.insert(2, &.{ "store:us", "store:sg", "category:tea/black", "brand:acme", "price:8", "rating:5" });
    try t.insert(3, &.{ "store:us", "category:tea/green", "brand:zen", "price:30" });
    try t.insert(4, &.{ "store:us", "store:sg", "category:coffee", "brand:zen", "price:8", "rating:3" });
    try t.insert(5, &.{ "store:us", "category:candy/gum", "brand:pop", "price:1.25", "rating:2" });

    {
        // nothing until update
        var result = try db.query(testing.allocator, .{});
        defer result.deinit();
        try testing.expectEqual(0, result.total);
    }
    try db.update();

    {
        // every document, cheapest first
        var result = try db.query(testing.allocator, .{ .sort = .{ .field = "price" }, .limit = 10 });
        defer result.deinit();
        try testing.expectEqual(5, result.total);
        try testing.expectEqualSlices(u32, &.{ 5, 2, 4, 1, 3 }, result.docs);
    }

    {
        // Singapore's tea, best rated first, with what the sidebar needs
        var result = try db.query(testing.allocator, .{
            .clauses = &.{
                .{ .name = "store", .values = &.{"sg"} },
                .{ .name = "category", .values = &.{"tea"} },
            },
            .facets = &.{
                .{ .name = "category" },
                .{ .name = "category", .parent = "tea" },
                .{ .name = "brand", .order = .count },
            },
            .sort = .{ .field = "rating", .desc = true },
            .limit = 10,
        });
        defer result.deinit();
        try testing.expectEqual(2, result.total);
        try testing.expectEqualSlices(u32, &.{ 2, 1 }, result.docs);

        // the category clause doesn't apply to the category facet: the
        // other categories are still offered
        try expectValues(&.{ .{ "coffee", 1 }, .{ "tea", 2 } }, result.facets[0]);
        try testing.expectEqual(true, result.facets[0].values[1].has_children);
        try expectValues(&.{ .{ "tea/black", 1 }, .{ "tea/green", 1 } }, result.facets[1]);
        try expectValues(&.{.{ "acme", 2 }}, result.facets[2]);
    }

    {
        // multi-select: acme is picked, zen shows what it'd add
        var result = try db.query(testing.allocator, .{
            .clauses = &.{
                .{ .name = "store", .values = &.{"us"} },
                .{ .name = "brand", .values = &.{"acme"} },
            },
            .facets = &.{
                .{ .name = "brand" },
                .{ .name = "brand", .disjunctive = false },
                .{ .name = "category", .min_count = 0 },
            },
        });
        defer result.deinit();
        try testing.expectEqual(2, result.total);
        try testing.expectEqual(0, result.docs.len);
        try expectValues(&.{ .{ "acme", 2 }, .{ "pop", 1 }, .{ "zen", 2 } }, result.facets[0]);
        try expectValues(&.{.{ "acme", 2 }}, result.facets[1]);
        try expectValues(&.{ .{ "candy", 0 }, .{ "coffee", 0 }, .{ "tea", 2 } }, result.facets[2]);
    }

    // gum can't be sold anymore, and zen's coffee is now tea
    try db.deleteDocument(5);
    try t.insert(4, &.{ "store:us", "store:sg", "category:tea/green", "brand:zen", "price:9" });
    var before = try db.query(testing.allocator, .{ .facets = &.{.{ .name = "category" }} });
    defer before.deinit();
    try db.update();

    {
        var result = try db.query(testing.allocator, .{
            .facets = &.{ .{ .name = "category" }, .{ .name = "brand" } },
            .sort = .{ .field = "rating" },
            .limit = 10,
        });
        defer result.deinit();
        try testing.expectEqual(4, result.total);
        // 3 and 4 don't have a rating
        try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, result.docs);
        try expectValues(&.{.{ "tea", 4 }}, result.facets[0]);
        try expectValues(&.{ .{ "acme", 2 }, .{ "zen", 2 } }, result.facets[1]);
        try testing.expectEqual(true, result.generation > before.generation);
    }

    // a result is of its generation, whatever happens after
    try testing.expectEqual(5, before.total);
    try expectValues(&.{ .{ "candy", 1 }, .{ "coffee", 1 }, .{ "tea", 3 } }, before.facets[0]);

    {
        var it = try db.children("category", "tea");
        defer it.deinit();
        const black = it.next().?;
        try testing.expectEqual("tea/black", black.value);
        try testing.expectEqual(1, black.count);
        try testing.expectEqual("tea/green", it.next().?.value);
        try testing.expectEqual(null, it.next());
    }

    try testing.expectError(error.UnknownSortField, db.query(testing.allocator, .{ .sort = .{ .field = "brand" } }));
    try testing.expectError(error.InvalidSortValue, t.insert(9, &.{ "store:us", "price:cheap" }));
}

fn expectMissing(db: *fdb.Database, id: u32) !void {
    var result = try db.query(testing.allocator, .{ .limit = 1000 });
    defer result.deinit();
    try testing.expectEqual(null, std.mem.indexOfScalar(u32, result.docs, id));
}

const TestPatch = struct {
    add: []const []const u8 = &.{},
    remove: []const []const u8 = &.{},
};

fn patch(db: *fdb.Database, id: u32, p: TestPatch) !void {
    var add: [16]fdb.Facet = undefined;
    var remove: [16]fdb.Facet = undefined;
    for (p.add, add[0..p.add.len]) |facet, *f| {
        const colon = std.mem.indexOfScalar(u8, facet, ':').?;
        f.* = toFacet(facet[0..colon], facet[colon + 1 ..]);
    }
    for (p.remove, remove[0..p.remove.len]) |facet, *f| {
        const colon = std.mem.indexOfScalar(u8, facet, ':').?;
        f.* = toFacet(facet[0..colon], facet[colon + 1 ..]);
    }
    try db.patchDocument(id, .{ .len = @intCast(p.add.len), .ptr = &add }, .{ .len = @intCast(p.remove.len), .ptr = &remove }, null);
}

// the values a document has for a facet
fn expectFacet(db: *fdb.Database, id: u32, name: []const u8, expected: []const []const u8) !void {
    var result = try db.query(testing.allocator, .{ .facets = &.{.{ .name = name }}, .clauses = &.{} });
    defer result.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(testing.allocator);
    for (result.facets[0].values) |v| {
        var r = try db.query(testing.allocator, .{ .limit = 1000, .clauses = &.{.{ .name = name, .values = &.{v.value} }} });
        defer r.deinit();
        if (std.mem.indexOfScalar(u32, r.docs, id) != null) {
            try found.append(testing.allocator, v.value);
        }
    }
    try testing.expectEqual(expected, found.items);
}

test "database: patches" {
    var t: TestDb = try .init();
    defer t.deinit();
    const db = t.db;

    try t.insert(1, &.{ "store:us", "store:sg", "category:tea/green", "price:12" });
    try db.update();

    // no longer available in sg, now in ca
    try patch(db, 1, .{ .add = &.{"store:ca"}, .remove = &.{"store:sg"} });
    try expectFacet(db, 1, "store", &.{ "sg", "us" });
    try db.update();
    try expectFacet(db, 1, "store", &.{ "ca", "us" });

    // adding what it has, removing what it doesn't: nothing
    try patch(db, 1, .{ .add = &.{"store:us"}, .remove = &.{ "store:mx", "category:tea" } });
    try db.update();
    try expectFacet(db, 1, "store", &.{ "ca", "us" });
    try expectFacet(db, 1, "category", &.{"tea"});

    // values are compared as they're indexed
    try patch(db, 1, .{ .remove = &.{"category:/tea//green/"}, .add = &.{"category:tea/black"} });
    try db.update();
    {
        var it = try db.children("category", "tea");
        defer it.deinit();
        try testing.expectEqual("tea/black", it.next().?.value);
        try testing.expectEqual(null, it.next());
    }

    // a sort field has one value
    try t.insert(2, &.{ "store:us", "price:5" });
    try patch(db, 1, .{ .add = &.{"price:3"} });
    try db.update();
    {
        var result = try db.query(testing.allocator, .{ .limit = 10, .sort = .{ .field = "price" } });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{ 1, 2 }, result.docs);
    }
    try patch(db, 1, .{ .add = &.{"price:30"} });
    try db.update();
    {
        var result = try db.query(testing.allocator, .{ .limit = 10, .sort = .{ .field = "price" } });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{ 2, 1 }, result.docs);
    }

    // an empty value removes them all
    try patch(db, 1, .{ .remove = &.{ "store:", "price:" } });
    try db.update();
    try expectFacet(db, 1, "store", &.{});
    {
        // a document without a price sorts last
        var result = try db.query(testing.allocator, .{ .limit = 10, .sort = .{ .field = "price", .desc = true } });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{ 2, 1 }, result.docs);
    }

    // changes queued between updates are applied in order, whatever they are
    try t.insert(3, &.{"store:us"});
    try patch(db, 3, .{ .add = &.{"store:ca"} });
    try db.deleteDocument(3);
    try patch(db, 3, .{ .add = &.{"store:sg"} });
    try patch(db, 3, .{ .add = &.{"store:mx"} });
    try patch(db, 3, .{ .remove = &.{"store:sg"} });
    // and survive a restart
    try t.reopen();
    try t.db.update();
    try expectFacet(t.db, 3, "store", &.{"mx"});

    // left without a facet, it's deleted
    try patch(t.db, 3, .{ .remove = &.{"store:mx"} });
    try t.db.update();
    try expectMissing(t.db, 3);

    // removing from a document that doesn't exist doesn't create it
    try patch(t.db, 4, .{ .remove = &.{"store:mx"} });
    try t.db.update();
    try expectMissing(t.db, 4);

    try testing.expectError(error.InvalidSortValue, patch(t.db, 1, .{ .add = &.{"price:cheap"} }));
    // a sort field's value is only checked when added
    try patch(t.db, 1, .{ .remove = &.{"price:cheap"} });
}

fn expectKeys(db: *fdb.Database, q: Query, expected: []const []const u8) !void {
    var result = try db.query(testing.allocator, q);
    defer result.deinit();
    try testing.expectEqual(expected, result.keys);
}

// the doc id a key has
fn docIdOf(db: *fdb.Database, key: []const u8) ?u32 {
    const snapshot = db.current.get();
    for (0..snapshot.doc_len) |id| {
        const k = snapshot.docKey(@intCast(id)) orelse continue;
        if (std.mem.eql(u8, k, key)) return @intCast(id);
    }
    return null;
}

test "database: mapped ids" {
    var t: TestDb = try .initMode(.mapped);
    defer t.deinit();

    try t.insertKeyed("tea-1", &.{ "store:us", "price:12" });
    try t.insertKeyed("tea-10", &.{ "store:us", "price:3" });
    try t.insertKeyed("coffee", &.{ "store:sg", "price:8" });
    try t.db.update();
    try expectKeys(t.db, .{ .limit = 10, .sort = .{ .field = "price" } }, &.{ "tea-10", "coffee", "tea-1" });
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"us"} }}, .sort = .{ .field = "price", .desc = true } }, &.{ "tea-1", "tea-10" });
    try testing.expectEqual(3, t.db.current.get().doc_len);

    // a key isn't a prefix of a longer one
    try t.db.patchKeyed("tea-1", .{ .len = 1, .ptr = &.{toFacet("price", "1")} }, .{ .len = 0, .ptr = &.{} }, null);
    try t.db.update();
    try expectKeys(t.db, .{ .limit = 10, .sort = .{ .field = "price" } }, &.{ "tea-1", "tea-10", "coffee" });

    // a freed id isn't reused by the update that frees it...
    const coffee = docIdOf(t.db, "coffee").?;
    try t.db.deleteKeyed("coffee");
    try t.insertKeyed("cocoa", &.{"store:sg"});
    try t.db.update();
    try testing.expectEqual(4, t.db.current.get().doc_len);
    try testing.expectEqual(null, docIdOf(t.db, "coffee"));
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"sg"} }} }, &.{"cocoa"});

    // ...but by the next
    try t.insertKeyed("mate", &.{"store:ar"});
    try t.db.update();
    try testing.expectEqual(4, t.db.current.get().doc_len);
    try testing.expectEqual(coffee, docIdOf(t.db, "mate").?);

    // re-inserting a document keeps its id
    const tea = docIdOf(t.db, "tea-10").?;
    try t.insertKeyed("tea-10", &.{"store:ca"});
    try t.db.update();
    try testing.expectEqual(tea, docIdOf(t.db, "tea-10").?);

    // the free ids are rebuilt on load
    const cocoa = docIdOf(t.db, "cocoa").?;
    try t.db.deleteKeyed("cocoa");
    try t.db.update();
    try t.reopen();
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"us"} }} }, &.{"tea-1"});
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"ca"} }} }, &.{"tea-10"});
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"sg"} }} }, &.{});
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"ar"} }} }, &.{"mate"});
    try t.insertKeyed("chai", &.{"store:in"});
    try t.db.update();
    try testing.expectEqual(cocoa, docIdOf(t.db, "chai").?);
    try testing.expectEqual(4, t.db.current.get().doc_len);

    // keys
    var long: [fdb.max_key_len + 1]u8 = @splat('k');
    try testing.expectError(error.KeyTooLong, t.insertKeyed(&long, &.{"store:us"}));
    try testing.expectError(error.InvalidKey, t.insertKeyed("", &.{"store:us"}));
    try t.insertKeyed(long[0..fdb.max_key_len], &.{"store:jp"});
    try t.db.update();
    try expectKeys(t.db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"jp"} }} }, &.{long[0..fdb.max_key_len]});

    // the other mode's functions
    try testing.expectError(error.WrongIdMode, t.insert(1, &.{"store:us"}));
    try testing.expectError(error.WrongIdMode, t.db.deleteDocument(1));

    // the mode is the database's
    t.close();
    try testing.expectError(error.IdModeMismatch, TestDb.open(t.path, .raw));
    t.set(try TestDb.open(t.path, .mapped));
}

test "schema: isolated patterns" {
    const schema: Snapshot.Schema = .{ .isolated = &.{ "fav:*", "recs", "x*" } };
    try testing.expectEqual(true, schema.isIsolated("fav:9001"));
    try testing.expectEqual(true, schema.isIsolated("fav:"));
    try testing.expectEqual(false, schema.isIsolated("fav"));
    try testing.expectEqual(true, schema.isIsolated("recs"));
    try testing.expectEqual(false, schema.isIsolated("recs2"));
    try testing.expectEqual(false, schema.isIsolated("rec"));
    try testing.expectEqual(true, schema.isIsolated("x"));
    try testing.expectEqual(true, schema.isIsolated("xyz"));
    try testing.expectEqual(false, schema.isIsolated("brand"));

    try testing.expectEqual(true, schema.isIsolatedKey("fav:1\x00tea/green"));
    try testing.expectEqual(false, schema.isIsolatedKey("brand\x00fav:1"));
    try testing.expectEqual(false, (Snapshot.Schema{}).isIsolatedKey("fav:1\x00tea"));

    try testing.expectEqual(true, Snapshot.Schema.validPattern("a"));
    try testing.expectEqual(true, Snapshot.Schema.validPattern("a*"));
    try testing.expectEqual(true, Snapshot.Schema.validPattern("*"));
    try testing.expectEqual(false, Snapshot.Schema.validPattern(""));
    try testing.expectEqual(false, Snapshot.Schema.validPattern("a*b"));
    try testing.expectEqual(false, Snapshot.Schema.validPattern("**"));
}

test "database: isolated facets" {
    var t: TestDb = try .init();
    defer t.deinit();

    // fav.* and recs are isolated (see TestDb)
    try t.insert(1, &.{ "store:us", "origin:china", "fav.9001:tea/green", "fav.9002:tea/green", "recs:9001" });
    try t.insert(2, &.{ "store:us", "origin:japan", "fav.9001:tea/green" });
    try t.insert(3, &.{ "store:us", "origin:china", "fav.9001:coffee" });
    try t.insert(4, &.{ "store:us", "origin:china" });
    try t.db.update();

    {
        // user 9001's favorite tea from china, with the counts of the rest
        for ([_]Query.Counting{ .forward, .sets }) |counting| {
            var result = try t.db.query(testing.allocator, .{
                .clauses = &.{
                    .{ .name = "fav.9001", .values = &.{"tea"} },
                    .{ .name = "origin", .values = &.{"china"} },
                },
                .facets = &.{.{ .name = "origin", .disjunctive = false }},
                .limit = 10,
                .counting = counting,
            });
            defer result.deinit();
            try testing.expectEqualSlices(u32, &.{1}, result.docs);
            try expectValues(&.{.{ "china", 1 }}, result.facets[0]);
        }
    }
    {
        // every favorite of 9001's: the hierarchy still applies
        var result = try t.db.query(testing.allocator, .{
            .clauses = &.{.{ .name = "fav.9001", .values = &.{ "tea", "coffee" } }},
            .facets = &.{.{ .name = "origin", .order = .count }},
            .limit = 10,
            .counting = .forward,
        });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, result.docs);
        try expectValues(&.{ .{ "china", 2 }, .{ "japan", 1 } }, result.facets[0]);
    }

    // they can't be counted
    for ([_][]const u8{ "fav.9001", "fav.", "recs" }) |name| {
        try testing.expectError(error.IsolatedFacet, t.db.query(testing.allocator, .{ .facets = &.{.{ .name = name }} }));
    }
    try testing.expectError(error.IsolatedFacet, t.db.query(testing.allocator, .{
        .facets = &.{ .{ .name = "origin" }, .{ .name = "fav.9001", .parent = "tea" } },
    }));

    // but they're listed
    {
        var it = try t.db.children("fav.9001", "");
        defer it.deinit();
        try testing.expectEqual("coffee", it.next().?.value);
        try testing.expectEqual("tea", it.next().?.value);
        try testing.expectEqual(null, it.next());
    }

    // and they're not in the forward index: doc 1 has store, origin
    var snapshot = t.db.current.get();
    try testing.expectEqual(2, snapshot.forward.get(1).len);
    try testing.expectEqual(8, snapshot.forward.postings);

    // the config can change: they're counted after a reopen without it
    t.close();
    t.set(try fdb.Database.init(testing.io, testing.allocator, .{
        .db_path = t.path,
        .hierarchy_sep = sep,
        .sort_fields = &sort_fields,
    }));
    snapshot = t.db.current.get();
    try testing.expectEqual(2 + 5, snapshot.forward.get(1).len);
    {
        var result = try t.db.query(testing.allocator, .{
            .clauses = &.{.{ .name = "origin", .values = &.{"china"} }},
            .facets = &.{.{ .name = "fav.9001" }},
            .counting = .forward,
        });
        defer result.deinit();
        try expectValues(&.{ .{ "coffee", 1 }, .{ "tea", 1 } }, result.facets[0]);
    }

    // and back
    try t.reopen();
    try testing.expectEqual(8, t.db.current.get().forward.postings);
}

test "database: invalid isolated patterns" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/db", .{tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    for ([_][]const u8{ "", "a*b", "**" }) |pattern| {
        try testing.expectError(error.InvalidIsolatedPattern, fdb.Database.init(testing.io, testing.allocator, .{
            .db_path = path,
            .isolated = &.{ "ok", pattern },
        }));
    }
}

test "database: raw ids" {
    var t: TestDb = try .init();
    defer t.deinit();
    try testing.expectError(error.WrongIdMode, t.insertKeyed("a", &.{"store:us"}));
    try testing.expectError(error.WrongIdMode, t.db.deleteKeyed("a"));

    try t.insert(1, &.{"store:us"});
    try t.db.update();
    {
        var result = try t.db.query(testing.allocator, .{ .limit = 10 });
        defer result.deinit();
        try testing.expectEqual(0, result.keys.len);
    }

    t.close();
    try testing.expectError(error.IdModeMismatch, TestDb.open(t.path, .mapped));
    t.set(try TestDb.open(t.path, .raw));
}

fn facetList(list: []const fdb.Facet) fdb.Facets {
    return .{ .len = @intCast(list.len), .ptr = list.ptr };
}

test "database: changes" {
    var t: TestDb = try .init();
    defer t.deinit();
    const db = t.db;

    const us = [_]fdb.Facet{toFacet("store", "us")};
    const ca = [_]fdb.Facet{toFacet("store", "ca")};
    {
        var changes = db.changes();
        defer changes.deinit();
        // in the order they're added, several to the same document
        try changes.insert(1, facetList(&us), null);
        try changes.patch(1, facetList(&ca), facetList(&us), null);
        try changes.insert(2, facetList(&us), null);
        try changes.delete(2);
        try changes.insert(3, facetList(&us), null);

        // a change that fails validation isn't added, the others stay
        const bad = [_]fdb.Facet{toFacet("price", "cheap")};
        try testing.expectError(error.InvalidSortValue, changes.insert(4, facetList(&bad), null));
        try testing.expectError(error.WrongIdMode, changes.insertKeyed("a", facetList(&us), null));
        try testing.expectEqual(5, changes.len());

        // nothing is queued until commit
        try db.update();
        try expectMissing(db, 1);

        try changes.commit();
        try testing.expectEqual(0, changes.len());
        try db.update();
        try expectFacet(db, 1, "store", &.{"ca"});
        try expectMissing(db, 2);
        try expectFacet(db, 3, "store", &.{"us"});

        // it can be reused
        try changes.delete(3);
        try changes.commit();
        try db.update();
        try expectMissing(db, 3);

        // an empty commit does nothing
        try changes.commit();
    }

    {
        // what isn't committed is discarded, and survives nothing
        var changes = db.changes();
        try changes.insert(9, facetList(&us), null);
        changes.deinit();
        try t.reopen();
        try t.db.update();
        try expectMissing(t.db, 9);
    }

    {
        // what's committed survives a restart, before the update
        var changes = t.db.changes();
        defer changes.deinit();
        try changes.insert(10, facetList(&us), null);
        try changes.insert(11, facetList(&ca), null);
        try changes.commit();
    }
    try t.reopen();
    try t.db.update();
    try expectFacet(t.db, 10, "store", &.{"us"});
    try expectFacet(t.db, 11, "store", &.{"ca"});
}

test "database: changes, mapped ids" {
    var t: TestDb = try .initMode(.mapped);
    defer t.deinit();
    const db = t.db;

    const us = [_]fdb.Facet{toFacet("store", "us")};
    const ca = [_]fdb.Facet{toFacet("store", "ca")};
    var changes = db.changes();
    defer changes.deinit();
    try changes.insertKeyed("a", facetList(&us), null);
    try changes.insertKeyed("ab", facetList(&us), null);
    try changes.patchKeyed("a", facetList(&ca), facetList(&us), null);
    try changes.deleteKeyed("ab");
    try testing.expectError(error.WrongIdMode, changes.insert(1, facetList(&us), null));
    try testing.expectError(error.InvalidKey, changes.insertKeyed("", facetList(&us), null));
    try changes.commit();
    try db.update();
    try expectKeys(db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"ca"} }} }, &.{"a"});
    try expectKeys(db, .{ .limit = 10, .clauses = &.{.{ .name = "store", .values = &.{"us"} }} }, &.{});
}

// Pairs of documents are queued together while updates run as fast as they
// can: an update must never apply half a pair.
test "database: changes are applied by the same update" {
    var t: TestDb = try .init();
    defer t.deinit();
    const db = t.db;

    const pairs = 2000;
    const Writer = struct {
        db: *fdb.Database,
        failed: bool = false,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.write() catch {
                self.failed = true;
            };
        }

        fn write(self: *@This()) !void {
            const us = [_]fdb.Facet{toFacet("store", "us")};
            var changes = self.db.changes();
            defer changes.deinit();
            for (0..pairs) |i| {
                try changes.insert(@intCast(2 * i), facetList(&us), null);
                try changes.insert(@intCast(2 * i + 1), facetList(&us), null);
                try changes.commit();
            }
        }
    };

    var writer: Writer = .{ .db = db };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});

    var updates: usize = 0;
    var partial: usize = 0;
    while (writer.done.load(.acquire) == false) : (updates += 1) {
        try db.update();
        const count = db.current.get().docCount();
        if (count % 2 != 0) partial += 1;
    }
    thread.join();
    try testing.expectEqual(false, writer.failed);
    try db.update();

    try testing.expectEqual(0, partial);
    try testing.expectEqual(2 * pairs, db.current.get().docCount());
    // otherwise, it didn't test much
    try testing.expectEqual(true, updates > 10);
}

// Payloads are read in their own transaction, from pooled connections,
// while updates write them.
test "database: payloads read while updating" {
    var t: TestDb = try .init();
    defer t.deinit();
    const db = t.db;

    const docs = 50;
    // Every update sets each document's payload to the same generation
    // number, so the payloads of one result are all equal.
    const setAll = struct {
        fn f(d: *fdb.Database, g: usize) !void {
            const store = [_]fdb.Facet{toFacet("store", "us")};
            var changes = d.changes();
            defer changes.deinit();
            var buf: [32]u8 = undefined;
            const payload = try std.fmt.bufPrint(&buf, "{{\"g\":{d}}}", .{g});
            for (0..docs) |id| {
                try changes.insert(@intCast(id), facetList(&store), payload);
            }
            try changes.commit();
            try d.update();
        }
    }.f;
    try setAll(db, 0);

    const Querier = struct {
        db: *fdb.Database,
        stop: *std.atomic.Value(bool),
        queries: std.atomic.Value(usize) = .init(0),
        failed: bool = false,

        fn run(self: *@This()) void {
            self.loop() catch {
                self.failed = true;
            };
        }

        fn loop(self: *@This()) !void {
            while (self.stop.load(.acquire) == false) : (_ = self.queries.fetchAdd(1, .monotonic)) {
                var result = try self.db.query(testing.allocator, .{ .limit = docs, .results = .payloads });
                defer result.deinit();
                try testing.expectEqual(docs, result.payloads.len);
                for (result.payloads) |payload| {
                    try testing.expectEqual(result.payloads[0].?, payload.?);
                }
            }
        }
    };

    var stop: std.atomic.Value(bool) = .init(false);
    var queriers: [4]Querier = @splat(.{ .db = db, .stop = &stop });
    var threads: [queriers.len]std.Thread = undefined;
    for (&threads, &queriers) |*thread, *q| {
        thread.* = try std.Thread.spawn(.{}, Querier.run, .{q});
    }

    var g: usize = 1;
    while (true) : (g += 1) {
        setAll(db, g) catch |err| {
            stop.store(true, .release);
            for (threads) |thread| thread.join();
            return err;
        };
        if (g < 50) continue;
        for (&queriers) |*q| {
            if (q.queries.load(.monotonic) < 100 and q.failed == false) break;
        } else break;
    }
    stop.store(true, .release);
    for (threads) |thread| thread.join();
    for (queriers) |q| {
        try testing.expectEqual(false, q.failed);
    }
}

// More queries reading payloads at once than the pool has connections: they
// wait for one, rather than fail or open more.
test "database: more concurrent payload queries than connections" {
    var t: TestDb = try .init();
    defer t.deinit();
    const us = [_]fdb.Facet{toFacet("store", "us")};
    for (0..20) |id| {
        try t.db.insertDocument(@intCast(id), facetList(&us), "[1]");
    }
    try t.db.update();

    const Querier = struct {
        db: *fdb.Database,
        failed: bool = false,

        fn run(self: *@This()) void {
            self.loop() catch {
                self.failed = true;
            };
        }

        fn loop(self: *@This()) !void {
            for (0..30) |_| {
                var result = try self.db.query(testing.allocator, .{ .limit = 20, .results = .payloads });
                defer result.deinit();
                for (result.payloads) |payload| try testing.expectEqual("[1]", payload.?);
            }
        }
    };
    var queriers: [48]Querier = @splat(.{ .db = t.db });
    var threads: [queriers.len]std.Thread = undefined;
    for (&threads, &queriers) |*thread, *q| {
        thread.* = try std.Thread.spawn(.{}, Querier.run, .{q});
    }
    for (threads) |thread| thread.join();
    for (queriers) |q| try testing.expectEqual(false, q.failed);
    try testing.expectEqual(true, t.db.storage.store.pool.items.len <= 32);
}

// A page of payloads is refused before it's all read.
test "database: payloads past the result limit" {
    var t: TestDb = try .init();
    defer t.deinit();
    const us = [_]fdb.Facet{toFacet("store", "us")};
    try t.db.insertDocument(1, facetList(&us), "[1,2,3]");
    try t.db.insertDocument(2, facetList(&us), "[4,5,6]");
    try t.db.update();

    const Storage = @import("Storage.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const k1 = Storage.payloadKey(1);
    const k2 = Storage.payloadKey(2);
    var out: [2]?[]const u8 = undefined;
    const store = t.db.storage.store;
    try store.getPayloads(&.{ &k1, &k2 }, arena.allocator(), &out, 14);
    try testing.expectEqual("[4,5,6]", out[1].?);
    try testing.expectError(error.ResultTooLarge, store.getPayloads(&.{ &k1, &k2 }, arena.allocator(), &out, 13));
}

test "database: payload errors" {
    var t: TestDb = try .init();
    defer t.deinit();
    const us = [_]fdb.Facet{toFacet("store", "us")};

    // json_checked
    try testing.expectError(error.InvalidJson, t.db.insertDocument(1, facetList(&us), "{nope"));
    try testing.expectError(error.InvalidJson, t.db.patchDocument(1, facetList(&us), facetList(&.{}), "1 2"));
    var changes = t.db.changes();
    defer changes.deinit();
    try testing.expectError(error.InvalidJson, changes.insert(1, facetList(&us), "[1,"));
    try testing.expectEqual(0, changes.len());

    const big = try testing.allocator.alloc(u8, fdb.max_payload_len + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectError(error.PayloadTooLong, t.db.insertDocument(1, facetList(&us), big));

    // empty is none, and valid whatever the mode
    try t.db.insertDocument(1, facetList(&us), "");
    try t.db.insertDocument(2, facetList(&us), "[1, 2]");
    try t.db.update();
    {
        var result = try t.db.query(testing.allocator, .{ .limit = 10, .results = .payloads, .format = .json });
        defer result.deinit();
        try testing.expectEqual("{\"total\":2,\"generation\":1,\"partial\":false,\"text_ignored\":false,\"results\":[null,[1, 2]],\"facets\":[]}", result.json);
    }

    // bytes can't be put in JSON
    t.close();
    t.set(try fdb.Database.init(testing.io, testing.allocator, .{ .db_path = t.path, .hierarchy_sep = sep, .sort_fields = &sort_fields, .isolated = &isolated }));
    try t.db.insertDocument(3, facetList(&us), "{nope");
    try testing.expectError(error.PayloadsNotJson, t.db.query(testing.allocator, .{ .limit = 10, .results = .payloads, .format = .json }));
    var ids = try t.db.query(testing.allocator, .{ .limit = 10, .format = .json });
    defer ids.deinit();
    try testing.expectEqual("{\"total\":2,\"generation\":1,\"partial\":false,\"text_ignored\":false,\"results\":[1,2],\"facets\":[]}", ids.json);
}

// Closing a database closes every connection: queries' pooled ones too. A
// leaked one keeps its file open, so the lowest free fd would climb.
test "database: closing releases every connection" {
    var t: TestDb = try .init();
    defer t.deinit();
    const us = [_]fdb.Facet{toFacet("store", "us")};
    try t.db.insertDocument(1, facetList(&us), "1");
    try t.db.update();

    const lowestFd = struct {
        fn f() !c_int {
            const fd = std.c.open("/dev/null", .{});
            if (fd < 0) return error.Open;
            _ = std.c.close(fd);
            return fd;
        }
    }.f;

    for (0..3) |round| {
        // the first round opens the pool's first connection
        const before = try lowestFd();
        t.close();
        t.set(try TestDb.open(t.path, .raw));
        var result = try t.db.query(testing.allocator, .{ .limit = 1, .results = .payloads });
        defer result.deinit();
        try testing.expectEqual("1", result.payloads[0].?);
        if (round != 0) {
            try testing.expectEqual(before, try lowestFd());
        }
    }
    // Pooled connections open the file SQLite resolved, not a relative path
    // that a chdir would change.
    try testing.expectEqual(true, std.fs.path.isAbsolute(t.db.storage.store.path));
}

// A version 1 database's pending changes are converted when it's opened, but
// not before it's known to be one we can open: an older version can still
// open one we refuse.
test "database: format 1 with pending changes" {
    var t: TestDb = try .init();
    defer t.deinit();
    t.close();

    const Sqlite = @import("Sqlite.zig");
    // version 1: replace, then its FacetKeys. patch, the u32 length of the
    // removes, the removes, then the adds.
    const changes = [_]struct { u32, []const u8 }{
        .{ 1, "\x01" ++ "\x08\x00store\x00us" ++ "\x09\x00color\x00r\xffd" },
        .{ 2, "\x01" ++ "\x08\x00store\x00us" },
        .{ 2, "\x02" ++ "\x0a\x00\x00\x00" ++ "\x08\x00store\x00us" ++ "\x08\x00store\x00ca" },
        .{ 3, "\x01" ++ "\x08\x00store\x00us" },
        .{ 3, "\x00" },
    };
    {
        const store = try Sqlite.open(testing.io, testing.allocator, t.path, .normal, 0);
        defer store.close();
        try store.put(.meta, "v", &.{1});
        for (changes, 0..) |change, seq| {
            var key: [12]u8 = undefined;
            std.mem.writeInt(u32, key[0..4], change[0], .big);
            std.mem.writeInt(u64, key[4..12], seq, .big);
            try store.put(.pending_a, &key, change[1]);
        }
    }

    try testing.expectError(error.IdModeMismatch, TestDb.open(t.path, .mapped));
    {
        const store = try Sqlite.open(testing.io, testing.allocator, t.path, .normal, 0);
        defer store.close();
        var reader = try store.reader();
        defer reader.deinit();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        _ = try reader.get(.meta, "v", testing.allocator, &buf);
        try testing.expectEqual(1, buf.items[0]);
    }

    t.set(try TestDb.open(t.path, .raw));
    try t.db.update();
    try expectFacet(t.db, 1, "store", &.{"us"});
    try expectFacet(t.db, 1, "color", &.{"r\xffd"});
    try expectFacet(t.db, 2, "store", &.{"ca"});
    try expectMissing(t.db, 3);

    // and it stays converted
    try t.reopen();
    try expectFacet(t.db, 2, "store", &.{"ca"});
}

// What a database is opened on has to be one: not a directory (where an
// older version kept its files), not something else's SQLite file, and not a
// newer format.
test "database: format" {
    var t: TestDb = try .init();
    defer t.deinit();
    t.close();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    defer testing.allocator.free(base);
    try testing.expectError(error.StorageCantOpen, TestDb.open(base, .raw));

    const Sqlite = @import("Sqlite.zig");
    const other = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/other.db", .{base}, 0);
    defer testing.allocator.free(other);
    {
        const store = try Sqlite.open(testing.io, testing.allocator, other, .normal, 0);
        defer store.close();
        try store.put(.meta, "something", "else");
    }
    try testing.expectError(error.UnsupportedFormat, TestDb.open(other, .raw));

    {
        const store = try Sqlite.open(testing.io, testing.allocator, t.path, .normal, 0);
        defer store.close();
        try store.put(.meta, "v", &.{99});
    }
    try testing.expectError(error.UnsupportedFormat, TestDb.open(t.path, .raw));

    {
        const store = try Sqlite.open(testing.io, testing.allocator, t.path, .normal, 0);
        defer store.close();
        try store.put(.meta, "v", &.{1});
    }
    t.set(try TestDb.open(t.path, .raw));
}

// An update that failed after swapping the queues leaves changes in the one
// being upgraded: the next update applies them, every one of them.
test "database: an interrupted update is finished" {
    var t: TestDb = try .init();
    defer t.deinit();
    t.close();

    {
        // With pending_state 0, pending_b is the one being upgraded. A change
        // is the big-endian id + sequence => replace, no payload, then its
        // FacetKeys.
        const Sqlite = @import("Sqlite.zig");
        const store = try Sqlite.open(testing.io, testing.allocator, t.path, .normal, 0);
        defer store.close();
        const value = [_]u8{ 1, 0 } ++ [_]u8{ 8, 0 } ++ "store\x00us".*;
        for ([_]u32{ 1, 2 }, 0..) |id, seq| {
            var key: [12]u8 = undefined;
            std.mem.writeInt(u32, key[0..4], id, .big);
            std.mem.writeInt(u64, key[4..12], seq, .big);
            try store.put(.pending_b, &key, &value);
        }
    }

    t.set(try TestDb.open(t.path, .raw));
    try t.db.update();
    try expectFacet(t.db, 1, "store", &.{"us"});
    try expectFacet(t.db, 2, "store", &.{"us"});

    // and new changes still work after it
    try t.insert(3, &.{"store:ca"});
    try t.db.update();
    try expectFacet(t.db, 3, "store", &.{"ca"});
    try expectFacet(t.db, 1, "store", &.{"us"});
}

// ---------------------------------------------------------------------------
// Full text search
// ---------------------------------------------------------------------------

const TextDb = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    db: *fdb.Database,
    closed: bool = false,

    fn init() !TextDb {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/db", .{tmp.sub_path}, 0);
        errdefer testing.allocator.free(path);
        return .{ .tmp = tmp, .path = path, .db = try open(path) };
    }

    fn open(path: [:0]const u8) !*fdb.Database {
        return fdb.Database.init(testing.io, testing.allocator, .{
            .db_path = path,
            .hierarchy_sep = sep,
            .sort_fields = &.{"price"},
            .text_fields = &.{ "title", "description" },
            .text_categories = &.{"category"},
            .text_attributes = &.{"ingredient"},
        });
    }

    fn reopen(self: *TextDb) !void {
        self.close();
        self.set(try open(self.path));
    }

    // A test that reopens it another way closes it, then sets the new one:
    // if that fails, deinit mustn't close it again.
    fn close(self: *TextDb) void {
        self.db.deinit();
        self.closed = true;
    }

    fn set(self: *TextDb, db: *fdb.Database) void {
        self.db = db;
        self.closed = false;
    }

    fn deinit(self: *TextDb) void {
        if (self.closed == false) self.db.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    // "name:value" pairs
    fn insert(self: *TextDb, id: u32, facets: []const []const u8) !void {
        var list: [16]fdb.Facet = undefined;
        for (facets, list[0..facets.len]) |facet, *f| {
            const colon = std.mem.indexOfScalar(u8, facet, ':').?;
            f.* = toFacet(facet[0..colon], facet[colon + 1 ..]);
        }
        try self.db.insertDocument(id, .{ .len = @intCast(facets.len), .ptr = &list }, null);
    }

    fn search(self: *TextDb, text: []const u8) !Query.Result {
        return self.db.query(testing.allocator, .{ .text = text, .limit = 100 });
    }

    fn expectSearch(self: *TextDb, text: []const u8, expected: []const u32) !void {
        var result = try self.search(text);
        defer result.deinit();
        errdefer std.debug.print("search \"{s}\": {any}\n", .{ text, result.docs });
        try testing.expectEqualSlices(u32, expected, result.docs);
        try testing.expectEqual(expected.len, result.total);
        try testing.expectEqual(false, result.partial);
    }
};

fn insertGroceries(t: *TextDb) !void {
    try t.insert(1, &.{ "title:Château Margaux", "category:alcohol/wine", "price:90" });
    try t.insert(2, &.{ "title:Heineken Lager", "category:alcohol/beer", "price:2" });
    try t.insert(3, &.{ "title:Non-Alcoholic Beer", "category:beverages/alcohol-free", "price:2" });
    try t.insert(4, &.{ "title:Root Beer", "category:beverages/soda", "price:1" });
    try t.insert(5, &.{ "title:Chicken Noodle Soup", "category:pantry/soup", "ingredient:meat/chicken", "price:3" });
    try t.insert(6, &.{ "title:Tomato Soup", "category:pantry/soup", "price:3" });
    try t.insert(7, &.{ "title:Frozen Chicken Nuggets", "category:frozen", "ingredient:meat/chicken", "price:2" });
    try t.insert(8, &.{ "title:Rum Chocolates", "description:Dark chocolate with alcohol", "category:sweets/chocolate", "price:5" });
    try t.insert(9, &.{ "title:Sugar Free Gum", "category:sweets/gum", "price:1" });
    try t.insert(10, &.{ "title:Cane Sugar", "category:pantry/sugar", "price:2" });
    try t.insert(11, &.{ "title:Basmati Rice", "category:pantry/rice", "price:4" });
    try t.insert(13, &.{ "title:Coke Zero Cherry", "category:beverages/soda", "price:1" });
    try t.insert(14, &.{ "title:No Name Ketchup", "category:pantry/ketchup", "price:1" });
    try t.insert(15, &.{ "title:Mac and Cheese", "category:pantry/meals", "price:1" });
    try t.insert(16, &.{ "title:Cheese Mac", "category:pantry/meals", "price:1" });
    try t.insert(17, &.{ "title:Gum sugarless", "category:sweets/gum", "price:1" });
    try t.db.update();
}

test "text: search" {
    var t: TextDb = try .init();
    defer t.deinit();
    try insertGroceries(&t);

    for (0..2) |round| {
        if (round == 1) {
            // what's loaded is what was built
            try t.reopen();
        }

        // Wine and beer are alcohol, because their category says so. The
        // chocolates mention it, after them. Non-alcoholic beer doesn't.
        try t.expectSearch("alcohol", &.{ 2, 1, 8 });

        // Lager is beer. Root beer and non-alcoholic beer are filed elsewhere.
        try t.expectSearch("beer", &.{ 2, 4, 3 });
        // unless that's what's asked for
        try t.expectSearch("root beer", &.{4});
        try t.expectSearch("alcohol free beer", &.{3});
        try t.expectSearch("non-alcoholic", &.{3});

        // every word: not nuggets, not tomato soup
        try t.expectSearch("chicken soup", &.{5});
        try t.expectSearch("chiken soup", &.{5});
        try t.expectSearch("CHICKEN", &.{ 5, 7 });

        try t.expectSearch("sugar", &.{10});
        try t.expectSearch("sugar free", &.{ 17, 9 });

        // words, not substrings: rice isn't ice
        try t.expectSearch("ice", &.{});
        try t.expectSearch("rice", &.{11});
        // prefixes
        try t.expectSearch("choc", &.{8});

        // "zero" and "no" are names here, not negations
        try t.expectSearch("cherry", &.{13});
        try t.expectSearch("zero", &.{13});
        try t.expectSearch("coke zero", &.{13});
        try t.expectSearch("no name", &.{14});
        try t.expectSearch("ketchup", &.{14});

        // the phrase is in the title, around the words not searched for
        try t.expectSearch("mac and cheese", &.{ 15, 16 });
        try t.expectSearch("sugar free gum", &.{ 9, 17 });
    }

    {
        // no document has both words: the ones with either
        var result = try t.search("tomato nuggets");
        defer result.deinit();
        try testing.expectEqual(true, result.partial);
        try testing.expectEqual(2, result.total);
    }
    {
        // Only soup 5 has both words, but not in the frozen aisle: there,
        // what has some of them.
        var result = try t.db.query(testing.allocator, .{
            .text = "chicken soup",
            .clauses = &.{.{ .name = "category", .values = &.{"frozen"} }},
            .limit = 10,
        });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{7}, result.docs);
        try testing.expectEqual(true, result.partial);
    }
    {
        // A panel counts what selecting its value gives: pantry has soup 5,
        // with both words. Frozen has the nuggets, with one of them.
        var result = try t.db.query(testing.allocator, .{
            .text = "chicken soup",
            .clauses = &.{.{ .name = "category", .values = &.{"frozen"} }},
            .facets = &.{.{ .name = "category" }},
        });
        defer result.deinit();
        try expectValues(&.{.{ "pantry", 1 }}, result.facets[0]);
    }
    {
        // nothing has either word in the gum aisle
        var result = try t.db.query(testing.allocator, .{
            .text = "chicken soup",
            .clauses = &.{.{ .name = "category", .values = &.{"sweets/gum"} }},
        });
        defer result.deinit();
        try testing.expectEqual(0, result.total);
        try testing.expectEqual(false, result.partial);
    }
    {
        // nothing to search for: as if there was no text, and it says so
        var result = try t.search("the");
        defer result.deinit();
        try testing.expectEqual(16, result.total);
        try testing.expectEqual(true, result.text_ignored);

        var searched = try t.search("beer");
        defer searched.deinit();
        try testing.expectEqual(false, searched.text_ignored);
    }
    {
        // with a sort: still by tier, then by price
        var result = try t.db.query(testing.allocator, .{ .text = "beer", .sort = .{ .field = "price", .desc = true }, .limit = 10 });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, result.docs);
    }
    {
        // and paged
        var result = try t.db.query(testing.allocator, .{ .text = "beer", .offset = 1, .limit = 1 });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{4}, result.docs);
        try testing.expectEqual(3, result.total);
    }
    {
        // the text is a clause: it's in the facet counts, even disjunctive ones
        var result = try t.db.query(testing.allocator, .{
            .text = "chicken",
            .clauses = &.{.{ .name = "category", .values = &.{"pantry"} }},
            .facets = &.{.{ .name = "category" }},
            .limit = 10,
        });
        defer result.deinit();
        try testing.expectEqualSlices(u32, &.{5}, result.docs);
        try expectValues(&.{ .{ "frozen", 1 }, .{ "pantry", 1 } }, result.facets[0]);
    }

    // changes
    try patch(t.db, 6, .{ .add = &.{"title:Chicken Tomato Soup"} });
    try t.db.deleteDocument(5);
    // a new category is a new label
    try t.insert(12, &.{ "title:Fizz", "category:beverages/cola" });
    try t.db.update();
    for (0..2) |round| {
        if (round == 1) try t.reopen();
        try t.expectSearch("chicken soup", &.{6});
        try t.expectSearch("tomato", &.{6});
        try t.expectSearch("cola", &.{12});
    }

    // removing the text removes it from the index
    try patch(t.db, 12, .{ .remove = &.{"title:"} });
    try t.db.update();
    try t.expectSearch("fizz", &.{});
    try t.expectSearch("cola", &.{12});
}

test "text: a stored empty facet name isn't a trigram" {
    const Storage = @import("Storage.zig");
    const schema: Snapshot.Schema = .{ .hierarchy_sep = sep, .text_fields = &.{"title"} };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    // as a document written before the empty name was reserved
    for ([_][]const u8{ "\x00zzz", "title\x00ab", "store\x00us" }) |key| {
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(key.len), .little);
        try buf.appendSlice(testing.allocator, &len);
        try buf.appendSlice(testing.allocator, key);
    }

    var expanded: Storage.FacetKeys.Expanded = .{};
    defer expanded.deinit(testing.allocator);
    const keys: Storage.FacetKeys = .{ .buf = buf.items };
    try keys.expand(testing.allocator, &expanded, &schema, .sorted);
    // the title's one trigram and the store
    try expectEqualStringLists(&.{ "\x00\x01ab", "store\x00us" }, expanded.keys.items);

    // without text fields, it's a facet like any other
    const plain: Snapshot.Schema = .{ .hierarchy_sep = sep };
    try keys.expand(testing.allocator, &expanded, &plain, .sorted);
    try expectEqualStringLists(&.{ "\x00zzz", "store\x00us", "title\x00ab" }, expanded.keys.items);
}

test "text: without text fields, the empty facet name is a facet" {
    var t: TestDb = try .init();
    defer t.deinit();
    try t.insert(1, &.{ ":x", "store:us" });
    try t.insert(2, &.{ ":y", "store:us" });
    try t.db.update();
    try t.reopen();

    var result = try t.db.query(testing.allocator, .{
        .clauses = &.{.{ .name = "", .values = &.{"x"} }},
        .facets = &.{.{ .name = "" }},
        .limit = 10,
    });
    defer result.deinit();
    try testing.expectEqualSlices(u32, &.{1}, result.docs);
    try expectValues(&.{ .{ "x", 1 }, .{ "y", 1 } }, result.facets[0]);

    var it = try t.db.children("", "");
    defer it.deinit();
    try testing.expectEqual("x", it.next().?.value);
}

test "query: selectRange" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    const lessThan = std.sort.asc(u32);
    for (0..600) |round| {
        var items: [300]u32 = undefined;
        const len = random.uintAtMost(usize, items.len);
        // few values (many equal), many values, already sorted and reversed
        const values: u32 = if (round % 2 == 0) 50 else 100_000;
        for (items[0..len]) |*item| item.* = random.uintLessThan(u32, values);
        switch (round % 5) {
            3 => std.mem.sortUnstable(u32, items[0..len], {}, lessThan),
            4 => std.mem.sortUnstable(u32, items[0..len], {}, std.sort.desc(u32)),
            else => {},
        }
        var sorted = items;
        std.mem.sortUnstable(u32, sorted[0..len], {}, lessThan);
        const end = random.uintAtMost(usize, len);
        const start = random.uintAtMost(usize, end);
        try testing.expectEqualSlices(u32, sorted[start..end], Query.selectRange(u32, items[0..len], start, end, {}, lessThan));
    }
}

test "text: a facet with the empty name from before can be removed" {
    var t: TestDb = try .init();
    defer t.deinit();
    try t.insert(1, &.{ ":x", "store:us" });
    try t.db.update();

    // with text fields, it can't be added, but it can be removed
    t.close();
    t.set(try fdb.Database.init(testing.io, testing.allocator, .{ .db_path = t.path, .hierarchy_sep = sep, .text_fields = &.{"title"} }));
    try testing.expectError(error.InvalidFacetName, patch(t.db, 1, .{ .add = &.{":y"} }));
    try patch(t.db, 1, .{ .remove = &.{":"} });
    try t.db.update();

    try t.reopen();
    var result = try t.db.query(testing.allocator, .{ .facets = &.{.{ .name = "" }}, .clauses = &.{.{ .name = "store", .values = &.{"us"} }} });
    defer result.deinit();
    try testing.expectEqual(1, result.total);
    try testing.expectEqual(0, result.facets[0].values.len);
}

test "text: a word that names a label isn't a typo" {
    var t: TextDb = try .init();
    defer t.deinit();
    // "soda" is only a category, "sofa" is in many titles: one edit apart
    try t.insert(1, &.{ "title:Fizz", "category:beverages/soda" });
    for (2..30) |id| try t.insert(@intCast(id), &.{ "title:Sofa cushion", "category:home" });
    try t.db.update();
    try t.expectSearch("soda", &.{1});
}

test "text: a config with only text fields is freed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/db", .{tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    // nothing else allocates the config's arena first
    const db = try fdb.Database.init(testing.io, testing.allocator, .{ .db_path = path, .text_fields = &.{"title"} });
    db.deinit();
}

test "text: invalid" {
    var t: TextDb = try .init();
    defer t.deinit();

    // The empty facet name is reserved for the text index.
    try testing.expectError(error.InvalidFacetName, t.insert(1, &.{":x"}));
    try testing.expectError(error.InvalidFacetName, t.db.query(testing.allocator, .{ .clauses = &.{.{ .name = "", .values = &.{"\x01ab"} }} }));
    try testing.expectError(error.IsolatedFacet, t.db.query(testing.allocator, .{ .facets = &.{.{ .name = "" }} }));

    try testing.expectError(error.InvalidFacetName, t.db.children("", ""));

    // text needs text fields: ignoring it would look like everything matched
    var plain: TestDb = try .init();
    defer plain.deinit();
    try testing.expectError(error.NoTextFields, plain.db.query(testing.allocator, .{ .text = "beer" }));

    var many: [fts.max_fields + 1][]const u8 = undefined;
    var names: [many.len][8]u8 = undefined;
    for (&many, &names, 0..) |*m, *n, i| m.* = try std.fmt.bufPrint(n, "t{d}", .{i});
    try testing.expectError(error.TooManyTextFields, fdb.Database.init(testing.io, testing.allocator, .{
        .db_path = t.path,
        .hierarchy_sep = sep,
        .text_fields = &many,
    }));

    // a facet is one thing
    for ([_]fdb.Config{
        .{ .db_path = t.path, .text_fields = &.{""} },
        .{ .db_path = t.path, .text_fields = &.{ "title", "title" } },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .sort_fields = &.{"title"} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_categories = &.{"title"} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_attributes = &.{"title"} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_categories = &.{""} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_attributes = &.{"price"}, .sort_fields = &.{"price"} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_categories = &.{"category"}, .text_attributes = &.{"category"} },
        .{ .db_path = t.path, .text_fields = &.{"title"}, .text_categories = &.{ "category", "category" } },
        .{ .db_path = t.path, .text_categories = &.{"category"} },
        .{ .db_path = t.path, .text_attributes = &.{"diet"} },
    }) |config| {
        try testing.expectError(error.InvalidTextFields, fdb.Database.init(testing.io, testing.allocator, config));
    }

    // trigrams can't be split by the hierarchy separator
    try testing.expectError(error.InvalidHierarchySep, fdb.Database.init(testing.io, testing.allocator, .{
        .db_path = t.path,
        .hierarchy_sep = 'a',
        .text_fields = &.{"title"},
    }));
}

// ---------------------------------------------------------------------------
// The text index against a model: random documents, patches, deletes and
// reloads. Every document's analyzed text, every trigram set and the labels
// must be what the model says. And searching must find exactly what checking
// every document finds: the candidates never miss a match.
// ---------------------------------------------------------------------------
const text_words = [_][]const u8{
    "Chicken",     "chiken",     "Soup",  "Tomato",     "Beer",   "Root",   "Non-Alcoholic", "alcohol",    "free",    "Sugar",
    "Zero",        "No",         "Name",  "Coke",       "Cherry", "0.0%",   "5.0%",
    "Bière",
    "sans",        "alcool",
    "ŠKODA",
    "МОЛОКО",
    "Gluten-Free", "bread",      "Rice",  "Ice",        "tea",    "teapot", "Teas",          "with",       "nuggets", "Alkoholfrei",
    "chickens",    "free range", "1,000", "Cuba Libre", "Chick",  "Chick",  "caf\xE9/bar",   "caf\xE9 au",
};
const text_categories = [_][]const u8{ "alcohol/beer", "alcohol/wine", "beverages/alcohol-free", "beverages/soda", "pantry/soup", "pantry/rice", "frozen", "sweets/gum", "tea/green" };
const text_ingredients = [_][]const u8{ "meat/chicken", "vegetable/tomato", "grain/rice" };
const text_queries = [_][]const u8{
    "chicken",     "chiken soup",   "beer",    "root beer", "alcohol",   "alcohol free", "non alcoholic beer", "sugar",
    "zero sugar",  "cherry",        "rice",    "ice",       "tea",       "skoda",
    "молоко",
    "tomato soup", "soup nuggets",
    "bière sans alcool",
    "gluten",      "chickens soup", "teapots", "wine",      "green tea", "chiken",       "chick",              "bar",
    "au",
};

const TextModelDoc = struct {
    exists: bool = false,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    category: ?usize = null,
    ingredient: ?usize = null,

    fn hasFacets(self: TextModelDoc) bool {
        return self.title != null or self.description != null or self.category != null or self.ingredient != null;
    }
};

fn randomText(src: Source, arena: Allocator) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (0..1 + src.below(4)) |i| {
        if (i != 0) try buf.append(arena, ' ');
        try buf.appendSlice(arena, text_words[src.below(text_words.len)]);
    }
    return buf.items;
}

fn textDocId(slot: usize) u32 {
    // dense, then spread out
    return @intCast(if (slot < 60) slot else 3000 + slot * 11);
}

const text_slots = 80;

fn randomTextDoc(src: Source, arena: Allocator) !TextModelDoc {
    var doc: TextModelDoc = .{ .exists = true };
    if (src.chance(90)) doc.title = try randomText(src, arena);
    if (src.chance(30)) doc.description = try randomText(src, arena);
    if (src.chance(80)) doc.category = src.below(text_categories.len);
    if (src.chance(30)) doc.ingredient = src.below(text_ingredients.len);
    if (doc.hasFacets() == false) doc.category = 0;
    return doc;
}

fn insertTextDoc(t: *TextDb, arena: Allocator, slot: usize, doc: TextModelDoc) !void {
    var facets: std.ArrayList([]const u8) = .empty;
    if (doc.title) |v| try facets.append(arena, try std.fmt.allocPrint(arena, "title:{s}", .{v}));
    if (doc.description) |v| try facets.append(arena, try std.fmt.allocPrint(arena, "description:{s}", .{v}));
    if (doc.category) |c| try facets.append(arena, try std.fmt.allocPrint(arena, "category:{s}", .{text_categories[c]}));
    if (doc.ingredient) |c| try facets.append(arena, try std.fmt.allocPrint(arena, "ingredient:{s}", .{text_ingredients[c]}));
    try t.insert(textDocId(slot), facets.items);
}

// replaces or removes the title, or moves it to another category
fn patchTextDoc(t: *TextDb, src: Source, arena: Allocator, slot: usize, doc: *TextModelDoc) !void {
    var p: TestPatch = .{};
    switch (src.below(3)) {
        0 => {
            const title = try randomText(src, arena);
            p.add = try arena.dupe([]const u8, &.{try std.fmt.allocPrint(arena, "title:{s}", .{title})});
            doc.title = title;
        },
        1 => {
            p.remove = &.{"title:"};
            doc.title = null;
        },
        else => {
            const c = src.below(text_categories.len);
            p.remove = &.{"category:"};
            p.add = try arena.dupe([]const u8, &.{try std.fmt.allocPrint(arena, "category:{s}", .{text_categories[c]})});
            doc.category = c;
        },
    }
    doc.exists = doc.hasFacets();
    if (doc.exists == false) doc.* = .{};
    try patch(t.db, textDocId(slot), p);
}

fn verifyText(t: *TextDb, model: []const TextModelDoc) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const snapshot = t.db.current.get();

    var analyzer: fts.Analyzer = .{};
    defer analyzer.deinit(testing.allocator);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(testing.allocator);
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(testing.allocator);

    // ---- every document's analyzed text, and the trigram sets ----
    var trigrams: std.StringArrayHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    for (model, 0..) |doc, slot| {
        const id = textDocId(slot);
        encoded.clearRetainingCapacity();
        if (doc.exists) {
            try fts.encode(testing.allocator, &analyzer, &.{ doc.title orelse "", doc.description orelse "" }, &encoded);
        }
        try testing.expectEqualSlices(u8, encoded.items, snapshot.docText(id));

        keys.clearRetainingCapacity();
        try fts.trigramKeys(testing.allocator, encoded.items, &keys);
        var i: usize = 0;
        while (i < keys.items.len) : (i += 4) {
            const gop = try trigrams.getOrPut(arena, try arena.dupe(u8, keys.items[i..][0..4]));
            if (gop.found_existing == false) gop.value_ptr.* = .empty;
            const list = gop.value_ptr;
            // a document's words can share trigrams
            if (list.items.len == 0 or list.items[list.items.len - 1] != id) try list.append(arena, id);
        }
    }
    for (trigrams.keys(), trigrams.values()) |key, docs| {
        const set = snapshot.get(key) orelse return error.TrigramNotFound;
        try expectSet(set, docs.items);
    }
    const facet_children: usize = if (snapshot.find(fts.facet)) |id| snapshot.children(id).len else 0;
    try testing.expectEqual(trigrams.count(), facet_children);

    // ---- labels: the words of every category and ingredient value ----
    var expected: std.ArrayList([]const u8) = .empty;
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (model) |doc| {
        if (doc.exists == false) continue;
        if (doc.category) |c| try addPaths(arena, &paths, "category", text_categories[c]);
        if (doc.ingredient) |c| try addPaths(arena, &paths, "ingredient", text_ingredients[c]);
    }
    for (paths.keys()) |path| {
        const name_end = std.mem.indexOfScalar(u8, path, 0).?;
        const kind: []const u8 = if (std.mem.eql(u8, path[0..name_end], "category")) "category" else "attribute";
        const last = path[(std.mem.lastIndexOfAny(u8, path, "/\x00").?) + 1 ..];
        encoded.clearRetainingCapacity();
        try encoded.appendSlice(testing.allocator, &.{ 0, 0 });
        try analyzer.field(testing.allocator, &encoded, 0, last);
        var words: fts.Words = .init(encoded.items);
        while (words.next()) |w| {
            if (fts.isLabelWord(w.text) == false) continue;
            try expected.append(arena, try std.fmt.allocPrint(arena, "{s} {s}{s} {s}", .{ kind, if (w.neg) "!" else "", w.text, path }));
        }
    }
    var actual: std.ArrayList([]const u8) = .empty;
    if (snapshot.labels) |labels| {
        for (labels.entries()) |entry| {
            try actual.append(arena, try std.fmt.allocPrint(arena, "{s} {s}{s} {s}", .{ @tagName(entry.kind), if (entry.neg) "!" else "", labels.text(entry), snapshot.set(entry.slot).name() }));
        }
    }
    const lessThan = struct {
        fn f(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.f;
    std.mem.sortUnstable([]const u8, expected.items, {}, lessThan);
    std.mem.sortUnstable([]const u8, actual.items, {}, lessThan);
    try expectEqualStringLists(expected.items, actual.items);

    // ---- searching finds what checking every document finds ----
    for (text_queries) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        var result = try t.db.query(testing.allocator, .{ .text = q, .limit = 1000 });
        defer result.deinit();

        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const found = (try fts.searchEverything(testing.allocator, scratch.allocator(), result.snapshot, &t.db.schema, q, .{})) orelse {
            try testing.expectEqual(snapshot.docCount(), result.total);
            continue;
        };
        defer found.matches.destroy(testing.allocator);

        try testing.expectEqual(found.partial, result.partial);
        try testing.expectEqual(found.hits.len, result.total);
        const docs = try arena.dupe(u32, result.docs);
        std.mem.sortUnstable(u32, docs, {}, std.sort.asc(u32));
        for (found.hits, docs) |hit, doc| try testing.expectEqual(hit.doc, doc);

        // ranked as every document's own hit says: by tier, then score
        const ranked_hits = try arena.dupe(fts.Hit, found.hits);
        std.mem.sortUnstable(fts.Hit, ranked_hits, {}, struct {
            fn before(_: void, a: fts.Hit, b: fts.Hit) bool {
                switch (fts.Hit.tierOrder(a, b)) {
                    .lt => return true,
                    .gt => return false,
                    .eq => {},
                }
                if (a.score != b.score) {
                    return a.score > b.score;
                }
                return a.doc < b.doc;
            }
        }.before);
        for (ranked_hits, result.docs) |hit, doc| try testing.expectEqual(hit.doc, doc);

        // a page is the same part of every result, however it's picked
        var page = try t.db.query(testing.allocator, .{ .text = q, .offset = 2, .limit = 3 });
        defer page.deinit();
        try testing.expectEqual(result.total, page.total);
        try testing.expectEqualSlices(u32, result.docs[@min(2, result.docs.len)..@min(5, result.docs.len)], page.docs);

        // A panel's counts are what selecting each value gives, even when the
        // text falls back to any word for some of them.
        for ([_][]const u8{ "alcohol", "beverages", "pantry", "frozen" }) |clause| {
            var faceted = try t.db.query(testing.allocator, .{
                .text = q,
                .clauses = &.{.{ .name = "category", .values = &.{clause} }},
                .facets = &.{.{ .name = "category" }},
            });
            defer faceted.deinit();
            for (faceted.facets[0].values) |value| {
                var selected = try t.db.query(testing.allocator, .{
                    .text = q,
                    .clauses = &.{.{ .name = "category", .values = &.{value.value} }},
                });
                defer selected.deinit();
                errdefer std.debug.print("{s} in {s}, {s}: {d} counted, {d} selected\n", .{ q, clause, value.value, value.count, selected.total });
                try testing.expectEqual(value.count, selected.total);
            }
        }

        // A clause without a panel narrows what the text search looks at
        // (Options.within). That's the text's hits in the clause, every word
        // first, either way it's judged.
        var every_any = (try fts.searchEverything(testing.allocator, scratch.allocator(), result.snapshot, &t.db.schema, q, .{ .any = true })).?;
        defer every_any.matches.destroy(testing.allocator);
        for ([_][]const u8{ "alcohol", "beverages", "pantry", "frozen", "sweets/gum" }) |clause| {
            const clauses: []const Query.Clause = &.{.{ .name = "category", .values = &.{clause} }};
            var in_clause = try t.db.query(testing.allocator, .{ .clauses = clauses, .limit = 1000 });
            defer in_clause.deinit();

            var all: std.ArrayList(u32) = .empty;
            var any: std.ArrayList(u32) = .empty;
            for (every_any.hits) |hit| {
                if (std.mem.indexOfScalar(u32, in_clause.docs, hit.doc) == null) {
                    continue;
                }
                try any.append(arena, hit.doc);
                if (hit.covered == every_any.words) {
                    try all.append(arena, hit.doc);
                }
            }
            const partial = all.items.len == 0 and any.items.len != 0 and every_any.words > 1;
            const want = if (partial) any.items else all.items;

            var ranked: ?[]const u32 = null;
            for ([_]fts.Judging{ .candidates, .within, .auto }) |judging| {
                errdefer std.debug.print("{s} in {s}, judging {s}\n", .{ q, clause, @tagName(judging) });
                var within = try t.db.query(testing.allocator, .{ .text = q, .clauses = clauses, .limit = 1000, .judging = judging });
                defer within.deinit();
                try testing.expectEqual(partial, within.partial);
                const sorted = try arena.dupe(u32, within.docs);
                std.mem.sortUnstable(u32, sorted, {}, std.sort.asc(u32));
                try testing.expectEqualSlices(u32, want, sorted);
                if (ranked) |r| {
                    try testing.expectEqualSlices(u32, r, within.docs);
                } else {
                    ranked = try arena.dupe(u32, within.docs);
                }
            }
        }

        // in tiers
        for (result.docs[0..result.docs.len -| 1], result.docs[@min(1, result.docs.len)..]) |a, b| {
            const ha = findHit(found.hits, a);
            const hb = findHit(found.hits, b);
            try testing.expectEqual(true, fts.Hit.tierOrder(ha, hb) != .gt);
        }
    }
}

fn findHit(hits: []const fts.Hit, doc: u32) fts.Hit {
    for (hits) |hit| {
        if (hit.doc == doc) return hit;
    }
    unreachable;
}

// name\x00value of the value and its ancestors
fn addPaths(arena: Allocator, paths: *std.StringArrayHashMapUnmanaged(void), name: []const u8, value: []const u8) !void {
    var end: usize = 0;
    while (end <= value.len) : (end += 1) {
        if (end != value.len and value[end] != '/') continue;
        try paths.put(arena, try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ name, value[0..end] }), {});
    }
}

fn expectEqualStringLists(expected: []const []const u8, actual: []const []const u8) !void {
    errdefer {
        std.debug.print("expected:\n", .{});
        for (expected) |e| std.debug.print("  {s}\n", .{e});
        std.debug.print("actual:\n", .{});
        for (actual) |a| std.debug.print("  {s}\n", .{a});
    }
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqual(e, a);
}

test "text: random updates and reloads against a model" {
    for (0..3) |seed| {
        errdefer std.debug.print("seed: {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const src: Source = .{ .random = prng.random() };

        var t: TextDb = try .init();
        defer t.deinit();
        var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();

        var model: [text_slots]TextModelDoc = @splat(.{});
        for (0..25) |step| {
            const changes = if (src.chance(10)) text_slots else 1 + src.below(12);
            for (0..changes) |_| {
                const slot = src.below(text_slots);
                const doc = &model[slot];
                if (doc.exists and src.chance(25)) {
                    try t.db.deleteDocument(textDocId(slot));
                    doc.* = .{};
                } else if (doc.exists and src.chance(50)) {
                    try patchTextDoc(&t, src, arena, slot, doc);
                } else {
                    doc.* = try randomTextDoc(src, arena);
                    try insertTextDoc(&t, arena, slot, doc.*);
                }
            }
            try t.db.update();
            if (step % 4 == 3) try t.reopen();
            try verifyText(&t, &model);
        }
    }
}
