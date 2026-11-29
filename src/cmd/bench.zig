// Benchmarks against test-db (the Open Food Facts export).
//
//   zig build bench -Doptimize=ReleaseFast -- [filter|facets|sort|mem|update <db copy>|scale [docs]]
//
// `update` writes to the database, so it wants the path of a copy:
//   cp -r test-db /tmp/bench-db && zig build bench -Doptimize=ReleaseFast -- update /tmp/bench-db
const std = @import("std");
const fdb = @import("facetdb");

const Query = fdb.Query;
const Clause = Query.Clause;

var io: std.Io = undefined;
var gpa: std.mem.Allocator = undefined;
var db: *fdb.Database = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const only: []const u8 = if (args.len > 1) args[1] else "";
    const path: [:0]const u8 = if (std.mem.eql(u8, only, "update")) blk: {
        if (args.len < 3) {
            std.debug.print("usage: bench update <path of a copy of the db>\n", .{});
            std.process.exit(1);
        }
        break :blk args[2];
    } else "test-db";

    if (std.mem.eql(u8, only, "mem")) {
        return benchMemory();
    }
    if (std.mem.eql(u8, only, "scale")) {
        const docs = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else 10_000_000;
        return benchScale(init.arena.allocator(), docs);
    }

    const t0 = now();
    db = try fdb.Database.init(io, gpa, .{ .db_path = path, .hierarchy_sep = '/' });
    defer db.deinit();
    std.debug.print("init: {d}ms\n", .{since(t0) / std.time.ns_per_ms});
    describe();

    if (std.mem.eql(u8, only, "update")) {
        return benchUpdates(init.arena.allocator(), path);
    }
    if (only.len == 0 or std.mem.eql(u8, only, "filter")) {
        try benchFilters();
    }
    if (only.len == 0 or std.mem.eql(u8, only, "facets")) {
        try benchFacets(init.arena.allocator());
    }
    if (only.len == 0 or std.mem.eql(u8, only, "sort")) {
        try benchSort(init.arena.allocator());
    }
}

fn describe() void {
    const snapshot = db.current.acquire();
    defer snapshot.release();

    var arrays: usize = 0;
    var roarings: usize = 0;
    var facets: usize = 0;
    var array_bytes: usize = 0;
    var roaring_bytes: usize = 0;
    var children_bytes: usize = 0;
    for (0..snapshot.slot_len) |id| {
        const slot = snapshot.slots.get(id);
        if (slot.children) |list| {
            children_bytes += 4 + 4 * list.len;
        }
        const set = slot.set orelse continue;
        if (std.mem.indexOfScalar(u8, set.name(), 0) == null) {
            facets += 1;
        } else if (set.kind == .array) {
            arrays += 1;
            array_bytes += set.sizeInBytes();
        } else {
            roarings += 1;
            roaring_bytes += set.sizeInBytes();
        }
    }

    var chunks: usize = 0;
    for (snapshot.forward.pages.pages) |maybe_page| {
        const page = maybe_page orelse continue;
        for (page) |chunk| chunks += @intFromBool(chunk != null);
    }
    const forward_bytes = chunks * 4 * (fdb.Snapshot.Forward.chunk_len + 1) + 4 * snapshot.forward.postings;

    var shard_bytes: usize = 0;
    for (snapshot.names.shards) |maybe_shard| {
        const shard = maybe_shard orelse continue;
        shard_bytes += 8 + 8 * shard.entries().len;
    }
    const slot_bytes = snapshot.slots.pages.len * @sizeOf(fdb.Snapshot.Slots.Page);

    std.debug.print("generation {d}: {d} docs, {d} facets, {d} sets, {d} postings\n", .{
        snapshot.generation, snapshot.docCount(), facets, arrays + roarings, snapshot.forward.postings,
    });
    std.debug.print("  sets     {d:>7}KB  {d} arrays ({d}KB), {d} bitmaps ({d}KB)\n", .{
        (array_bytes + roaring_bytes) / 1024, arrays, array_bytes / 1024, roarings, roaring_bytes / 1024,
    });
    std.debug.print("  forward  {d:>7}KB  {d} chunks\n", .{ forward_bytes / 1024, chunks });
    std.debug.print("  slots    {d:>7}KB  {d} pages\n", .{ slot_bytes / 1024, snapshot.slots.pages.len });
    std.debug.print("  names    {d:>7}KB  {d} shards\n", .{ shard_bytes / 1024, snapshot.names.shards.len });
    std.debug.print("  children {d:>7}KB\n\n", .{children_bytes / 1024});
}

const filters = [_]struct { []const u8, []const Clause }{
    .{ "everything", &.{} },
    .{ "1 set", &.{
        .{ .name = "category", .values = &.{"snacks"} },
    } },
    .{ "2 sets", &.{
        .{ .name = "category", .values = &.{"snacks"} },
        .{ .name = "diet", .values = &.{"vegetarian"} },
    } },
    .{ "3 large sets", &.{
        .{ .name = "category", .values = &.{"pantry"} },
        .{ .name = "storage", .values = &.{"shelf-stable"} },
        .{ .name = "processing", .values = &.{"ultra-processed"} },
    } },
    .{ "OR 5 (nutri-score a-e)", &.{
        .{ .name = "nutri-score", .values = &.{ "a", "b", "c", "d", "e" } },
    } },
    .{ "OR 3 & 2 sets", &.{
        .{ .name = "nutri-score", .values = &.{ "a", "b", "c" } },
        .{ .name = "category", .values = &.{"snacks"} },
        .{ .name = "diet", .values = &.{"vegetarian"} },
    } },
    .{ "selective (3 sets)", &.{
        .{ .name = "category", .values = &.{"pantry/stock"} },
        .{ .name = "label", .values = &.{"organic"} },
        .{ .name = "nutri-score", .values = &.{"a"} },
    } },
    .{ "organic & nutri:a", &.{
        .{ .name = "label", .values = &.{"organic"} },
        .{ .name = "nutri-score", .values = &.{"a"} },
    } },
    .{ "empty early", &.{
        .{ .name = "category", .values = &.{"baby"} },
        .{ .name = "category", .values = &.{"alcohol"} },
        .{ .name = "storage", .values = &.{"shelf-stable"} },
    } },
};

const Run = struct {
    q: Query,

    fn run(self: *Run) !u64 {
        var result = try db.query(gpa, self.q);
        defer result.deinit();
        var sum: u64 = result.total;
        for (result.docs) |doc| sum +%= doc;
        for (result.facets) |panel| {
            for (panel.values) |value| sum +%= value.count;
        }
        return sum;
    }
};

fn benchFilters() !void {
    std.debug.print("{s:<28} {s:>10} {s:>12} {s:>14}\n", .{ "filter", "matches", "count ns", "+20 by id ns" });
    for (filters) |f| {
        var result = try db.query(gpa, .{ .clauses = f[1] });
        const total = result.total;
        result.deinit();

        const count_ns = try bench(Run{ .q = .{ .clauses = f[1] } });
        const page_ns = try bench(Run{ .q = .{ .clauses = f[1], .limit = 20 } });
        std.debug.print("{s:<28} {d:>10} {d:>12} {d:>14}\n", .{ f[0], total, count_ns, page_ns });
    }
    std.debug.print("\n", .{});
}

fn benchFacets(arena: std.mem.Allocator) !void {
    const snapshot = db.current.acquire();
    defer snapshot.release();

    // one panel per facet, except brand
    var others: std.ArrayList(Query.Facet) = .empty;
    for (0..snapshot.slot_len) |id| {
        const set = snapshot.slots.get(id).set orelse continue;
        if (std.mem.indexOfScalar(u8, set.name(), 0) == null and std.mem.eql(u8, set.name(), "brand") == false) {
            try others.append(arena, .{ .name = set.name(), .disjunctive = false });
        }
    }

    const panels = [_]struct { []const u8, []const Query.Facet }{
        .{ "category", &.{.{ .name = "category", .disjunctive = false }} },
        .{ "all but brand", others.items },
        .{ "brand top 10", &.{.{ .name = "brand", .order = .count, .limit = 10, .disjunctive = false }} },
        .{ "brand all", &.{.{ .name = "brand", .disjunctive = false }} },
    };

    std.debug.print("facet counts, µs per query (the filter included)\n", .{});
    std.debug.print("{s:<24} {s:>8} | {s:<14} {s:>9} {s:>9} {s:>9}\n", .{ "filter", "matches", "panels", "sets", "forward", "auto" });
    for (filters) |f| {
        var result = try db.query(gpa, .{ .clauses = f[1] });
        const total = result.total;
        result.deinit();
        if (total == 0) continue;

        for (panels) |p| {
            var times: [3]u64 = undefined;
            for ([_]Query.Counting{ .sets, .forward, .auto }, &times) |counting, *ns| {
                ns.* = try benchFor(Run{ .q = .{ .clauses = f[1], .facets = p[1], .counting = counting } }, 200 * std.time.ns_per_ms);
            }
            std.debug.print("{s:<24} {d:>8} | {s:<14} {d:>9.1} {d:>9.1} {d:>9.1}{s}\n", .{
                f[0],                                                                                                                                     total,        p[0],
                us(times[0]),                                                                                                                             us(times[1]), us(times[2]),
                if (times[2] > @min(times[0], times[1]) * 3 / 2 and times[2] > @min(times[0], times[1]) + 2000) "  <-- auto picked the slow one" else "",
            });
        }
    }

    std.debug.print("\na store's page: 2 clauses, 4 panels (category, brand top 10, nutri-score, label), 20 docs\n", .{});
    const page_ns = try bench(Run{ .q = .{
        .clauses = &.{
            .{ .name = "category", .values = &.{"snacks"} },
            .{ .name = "diet", .values = &.{"vegetarian"} },
        },
        .facets = &.{
            .{ .name = "category" },
            .{ .name = "brand", .order = .count, .limit = 10 },
            .{ .name = "nutri-score" },
            .{ .name = "label" },
        },
        .limit = 20,
    } });
    std.debug.print("  {d:.1}µs\n\n", .{us(page_ns)});
}

// test-db has no sort field, so this builds its own indexes (no storage):
// documents with a price and a few facets.
fn benchSort(arena: std.mem.Allocator) !void {
    const Snapshot = fdb.Snapshot;
    const Transition = @import("facetdb").Transition;

    const doc_count = 1_000_000;
    const schema: Snapshot.Schema = .{ .sort_fields = &.{"price"} };
    var state: Transition.State = .init(gpa);
    defer state.deinit();
    var current: Snapshot.Current = .init(try Snapshot.initEmpty(&state.pool, &schema));
    defer current.get().destroy();

    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();

    // set i has roughly 1 in 2^i documents
    var names: [16][]const u8 = undefined;
    for (&names, 0..) |*name, i| {
        name.* = try std.fmt.allocPrint(arena, "f\x00{d:0>2}", .{i});
    }

    const t0 = now();
    {
        var transition: Transition = try .init(gpa, &schema, &state, current.get());
        defer transition.deinit();
        var keys: [16][]const u8 = undefined;
        for (0..doc_count) |id| {
            var len: usize = 0;
            const bits = random.int(u32);
            for (names, 0..) |name, i| {
                if (i == 0 or bits & ((@as(u32, 1) << @intCast(i)) - 1) == 0) {
                    keys[len] = name;
                    len += 1;
                }
            }
            const price: f64 = @floatFromInt(random.uintLessThan(u32, 100_000));
            try transition.change(@intCast(id), null, .{ .keys = keys[0..len], .values = &.{price} });
        }
        try transition.finish();
        current.publish(transition.commit());
    }
    std.debug.print("sorting: {d} docs with a price, built in {d}ms\n", .{ doc_count, since(t0) / std.time.ns_per_ms });
    std.debug.print("{s:>10} {s:>8} | {s:>10} {s:>10} {s:>10}   µs for a page of 20\n", .{ "matches", "offset", "walk", "gather", "auto" });

    for ([_]usize{ 0, 2, 5, 8, 11, 14 }) |i| {
        for ([_]u32{ 0, 1000 }) |offset| {
            const clauses: []const Clause = &.{.{ .name = "f", .values = &.{names[i][2..]} }};
            var times: [3]u64 = undefined;
            var total: u32 = 0;
            for ([_]Query.Sorting{ .walk, .gather, .auto }, &times) |sorting, *ns| {
                const q: Query = .{ .clauses = clauses, .sort = .{ .field = "price" }, .offset = offset, .limit = 20, .sorting = sorting };
                var ctx: SnapshotRun = .{ .q = q, .current = &current, .schema = &schema };
                total = @intCast(try ctx.run());
                ns.* = try benchFor(ctx, 200 * std.time.ns_per_ms);
            }
            std.debug.print("{d:>10} {d:>8} | {d:>10.1} {d:>10.1} {d:>10.1}{s}\n", .{
                total,        offset,
                us(times[0]), us(times[1]),
                us(times[2]), if (times[2] > @min(times[0], times[1]) * 3 / 2 and times[2] > @min(times[0], times[1]) + 2000) "  <-- auto picked the slow one" else "",
            });
        }
    }

    // how long changing prices takes
    std.debug.print("\nprice changes (index update only, no storage)\n", .{});
    for ([_]usize{ 1, 100, 10_000, 200_000 }) |changes| {
        var transition: Transition = try .init(gpa, &schema, &state, current.get());
        defer transition.deinit();
        const snapshot = current.get();
        var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer used.deinit(gpa);
        const t1 = now();
        while (used.count() < changes) {
            const id = random.uintLessThan(u32, doc_count);
            if ((try used.getOrPut(gpa, id)).found_existing) continue;
            const price: f64 = @floatFromInt(random.uintLessThan(u32, 100_000));
            // only the price changes: same keys
            var keys: [16][]const u8 = undefined;
            var len: usize = 0;
            for (snapshot.forward.get(id)) |slot| {
                keys[len] = snapshot.set(slot).name();
                len += 1;
            }
            std.mem.sortUnstable([]const u8, keys[0..len], {}, lessThan);
            try transition.change(id, .{ .keys = keys[0..len], .values = &.{snapshot.sorts[0].get(id)} }, .{ .keys = keys[0..len], .values = &.{price} });
        }
        const t2 = now();
        try transition.finish();
        current.publish(transition.commit());
        std.debug.print("  {d:>7} docs: {d:>9.1}µs (+ {d:.1}µs collecting them)\n", .{ changes, us(since(t2)), us(@intCast(t1.durationTo(t2).nanoseconds)) });
    }
    std.debug.print("\n", .{});
}

// What a much larger database costs to build and update, without storage:
// the documents are made up and fed to the indexes the way Builder.load does.
fn benchScale(arena: std.mem.Allocator, doc_count: u32) !void {
    const Snapshot = fdb.Snapshot;
    const Transition = fdb.Transition;
    const batch = 1 << 20;

    const schema: Snapshot.Schema = .{ .hierarchy_sep = '/', .sort_fields = &.{"price"} };
    var state: Transition.State = .init(gpa);
    defer state.deinit();
    var current: Snapshot.Current = .init(try Snapshot.initEmpty(&state.pool, &schema));
    defer current.get().destroy();

    // 3 stores, 400 categories in 3 levels, 8 attributes with 12 values,
    // and 1 brand for every 20 documents
    const brand_count = @max(1, doc_count / 20);
    const Gen = struct {
        arena: std.mem.Allocator,
        brand_count: u32,
        buf: [16][]const u8 = undefined,

        // sorted, with the ancestors
        fn keys(self: *@This(), random: std.Random) ![]const []const u8 {
            var len: usize = 0;
            const a = random.uintLessThan(u32, 8);
            // most brands are small, a few are huge
            const r = random.float(f64);
            const brand: u32 = @intFromFloat(r * r * r * @as(f64, @floatFromInt(self.brand_count - 1)));
            const cat = random.uintLessThan(u32, 400);
            self.buf[len] = try std.fmt.allocPrint(self.arena, "attr{d}\x00v{d:0>2}", .{ a, random.uintLessThan(u32, 12) });
            len += 1;
            self.buf[len] = try std.fmt.allocPrint(self.arena, "attr{d}\x00v{d:0>2}", .{ (a + 1) % 8, random.uintLessThan(u32, 12) });
            len += 1;
            self.buf[len] = try std.fmt.allocPrint(self.arena, "brand\x00b{d:0>7}", .{brand});
            len += 1;
            self.buf[len] = try std.fmt.allocPrint(self.arena, "category\x00c{d}", .{cat % 8});
            len += 1;
            self.buf[len] = try std.fmt.allocPrint(self.arena, "category\x00c{d}/s{d}", .{ cat % 8, cat % 40 });
            len += 1;
            self.buf[len] = try std.fmt.allocPrint(self.arena, "category\x00c{d}/s{d}/t{d:0>3}", .{ cat % 8, cat % 40, cat });
            len += 1;
            for ([_][]const u8{ "store\x00ca", "store\x00sg", "store\x00us" }, 0..) |store, i| {
                if (i == 2 or random.boolean()) {
                    self.buf[len] = store;
                    len += 1;
                }
            }
            std.mem.sortUnstable([]const u8, self.buf[0..len], {}, lessThan);
            return self.buf[0..len];
        }
    };

    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();

    std.debug.print("scale: {d} docs, in batches of {d}\n", .{ doc_count, batch });
    const t0 = now();
    var id: u32 = 0;
    while (id < doc_count) {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var gen: Gen = .{ .arena = scratch.allocator(), .brand_count = brand_count };

        var transition: Transition = try .init(gpa, &schema, &state, current.get());
        defer transition.deinit();
        const end = @min(doc_count, id + batch);
        const t1 = now();
        while (id < end) : (id += 1) {
            const price: f64 = @floatFromInt(random.uintLessThan(u32, 50_000));
            try transition.change(id, null, .{ .keys = try gen.keys(random), .values = &.{price} });
        }
        const t2 = now();
        try transition.finish();
        current.publish(transition.commit());
        std.debug.print("  {d:>9} docs: collect {d:>5}ms, build {d:>5}ms\n", .{ id, @divTrunc(t1.durationTo(t2).nanoseconds, std.time.ns_per_ms), since(t2) / std.time.ns_per_ms });
    }
    std.debug.print("  total {d}ms\n", .{since(t0) / std.time.ns_per_ms});

    {
        const snapshot = current.get();
        std.debug.print("  {d} sets, {d} postings, forward ~{d}MB\n\n", .{ snapshot.names.count, snapshot.forward.postings, snapshot.forward.postings * 4 / 1024 / 1024 });
    }

    std.debug.print("updates (index only, no storage): n docs get new facets and a new price\n", .{});
    _ = arena;
    for ([_]u32{ 1, 100, 10_000, 100_000 }) |n| {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var gen: Gen = .{ .arena = scratch.allocator(), .brand_count = brand_count };

        const snapshot = current.get();
        var transition: Transition = try .init(gpa, &schema, &state, snapshot);
        defer transition.deinit();
        var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer used.deinit(gpa);

        const t1 = now();
        while (used.count() < n) {
            const doc = random.uintLessThan(u32, doc_count);
            if ((try used.getOrPut(gpa, doc)).found_existing) continue;

            var old_keys: [16][]const u8 = undefined;
            var len: usize = 0;
            for (snapshot.forward.get(doc)) |slot| {
                old_keys[len] = snapshot.set(slot).name();
                len += 1;
            }
            std.mem.sortUnstable([]const u8, old_keys[0..len], {}, lessThan);
            const price: f64 = @floatFromInt(random.uintLessThan(u32, 50_000));
            try transition.change(
                doc,
                .{ .keys = old_keys[0..len], .values = &.{snapshot.sorts[0].get(doc)} },
                .{ .keys = try gen.keys(random), .values = &.{price} },
            );
        }
        const t2 = now();
        try transition.finish();
        current.publish(transition.commit());
        std.debug.print("  {d:>7} docs: build {d:>9.2}ms (collect {d:.2}ms)\n", .{ n, ms(since(t2)), ms(@intCast(t1.durationTo(t2).nanoseconds)) });
    }

    std.debug.print("\nqueries\n", .{});
    const queries = [_]struct { []const u8, Query }{
        .{ "store:sg, 20 cheapest", .{
            .clauses = &.{.{ .name = "store", .values = &.{"sg"} }},
            .sort = .{ .field = "price" },
            .limit = 20,
        } },
        .{ "store:sg & category:c3/s3, 4 panels, 20 cheapest", .{
            .clauses = &.{
                .{ .name = "store", .values = &.{"sg"} },
                .{ .name = "category", .values = &.{"c3/s3"} },
            },
            .facets = &.{
                .{ .name = "category", .parent = "c3" },
                .{ .name = "brand", .order = .count, .limit = 10 },
                .{ .name = "attr0" },
                .{ .name = "attr1" },
            },
            .sort = .{ .field = "price" },
            .limit = 20,
        } },
        .{ "+ attr1:v03 & attr2:v05 (selective)", .{
            .clauses = &.{
                .{ .name = "store", .values = &.{"sg"} },
                .{ .name = "category", .values = &.{"c3/s3"} },
                .{ .name = "attr1", .values = &.{"v03"} },
                .{ .name = "attr2", .values = &.{"v05"} },
            },
            .facets = &.{
                .{ .name = "category", .parent = "c3" },
                .{ .name = "brand", .order = .count, .limit = 10 },
                .{ .name = "attr0" },
                .{ .name = "attr1" },
            },
            .sort = .{ .field = "price" },
            .limit = 20,
        } },
    };
    for (queries) |q| {
        var ctx: SnapshotRun = .{ .q = q[1], .current = &current, .schema = &schema };
        const total = try ctx.run();
        const ns = try benchFor(ctx, 300 * std.time.ns_per_ms);
        std.debug.print("  {s:<52} {d:>9} matches {d:>10.1}µs\n", .{ q[0], total, us(ns) });
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const SnapshotRun = struct {
    q: Query,
    current: *fdb.Snapshot.Current,
    schema: *const fdb.Snapshot.Schema,

    fn run(self: *SnapshotRun) !u64 {
        const snapshot = self.current.acquire();
        var result = self.q.run(gpa, snapshot, self.schema) catch |err| {
            snapshot.release();
            return err;
        };
        defer result.deinit();
        return result.total;
    }
};

// Changes the facets of n documents, and times the update.
fn benchUpdates(arena: std.mem.Allocator, path: [:0]const u8) !void {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();

    std.debug.print("update: n documents get a new brand and lose or gain label:organic\n", .{});
    std.debug.print("{s:>8} {s:>12} {s:>12}\n", .{ "docs", "queue ms", "update ms" });

    for ([_]usize{ 1, 1, 10, 100, 1000, 10_000, 100_000 }) |n| {
        const snapshot = db.current.acquire();
        defer snapshot.release();

        var all: std.ArrayList(u32) = .empty;
        defer all.deinit(gpa);
        try all.resize(gpa, snapshot.docCount());
        _ = snapshot.all.range(0, all.items);

        const t0 = now();
        var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer used.deinit(gpa);
        var facets: std.ArrayList(fdb.Facet) = .empty;
        while (used.count() < @min(n, all.items.len)) {
            const id = all.items[random.uintLessThan(usize, all.items.len)];
            if ((try used.getOrPut(gpa, id)).found_existing) continue;

            facets.clearRetainingCapacity();
            var organic = false;
            for (snapshot.forward.get(id)) |slot| {
                const set = snapshot.set(slot);
                if (std.mem.eql(u8, set.facetName(), "brand")) continue;
                if (std.mem.eql(u8, set.name(), "label\x00organic")) {
                    organic = true;
                    continue;
                }
                try facets.append(arena, facet(set.facetName(), set.facetValue()));
            }
            if (organic == false) {
                try facets.append(arena, facet("label", "organic"));
            }
            const brand = try std.fmt.allocPrint(arena, "bench-{d}", .{random.uintLessThan(u32, 5000)});
            try facets.append(arena, facet("brand", brand));
            try db.insertDocument(id, .{ .len = @intCast(facets.items.len), .ptr = facets.items.ptr });
        }
        const t1 = now();
        try db.update();
        std.debug.print("{d:>8} {d:>12.2} {d:>12.2}\n", .{ n, ms(@intCast(t0.durationTo(t1).nanoseconds)), ms(since(t1)) });
    }
    describe();

    // The indexes that all those updates led to have to be the same as the
    // ones built from scratch.
    const incremental = try digest();
    db.deinit();
    db = try fdb.Database.init(io, gpa, .{ .db_path = path, .hierarchy_sep = '/' });
    const reloaded = try digest();
    std.debug.print("incremental updates == reloaded from disk: {s}\n", .{if (incremental == reloaded) "yes" else "NO, THIS IS A BUG"});
    if (incremental != reloaded) {
        std.process.exit(1);
    }
}

// A hash of everything in the current generation that doesn't depend on
// which slot a set happens to be in.
fn digest() !u64 {
    const snapshot = db.current.acquire();
    defer snapshot.release();

    const hash = std.hash.Wyhash.hash;
    var sum: u64 = 0;
    var buf: [1024]u32 = undefined;

    // sets, and each one's children in order
    for (0..snapshot.slot_len) |id| {
        const slot = snapshot.slots.get(id);
        const set = slot.set orelse continue;
        var h = hash(0, set.name());
        var it = set.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) break;
            h = hash(h, std.mem.sliceAsBytes(docs));
        }
        for (snapshot.children(@intCast(id))) |child| {
            h = hash(h, snapshot.set(child).name());
        }
        sum +%= h;
    }

    // what each document is in
    var it = snapshot.all.iterator();
    while (true) {
        const docs = it.next(&buf);
        if (docs.len == 0) break;
        for (docs) |doc| {
            var h: u64 = 0;
            for (snapshot.forward.get(doc)) |id| {
                h +%= hash(doc, snapshot.set(id).name());
            }
            sum +%= hash(h, std.mem.asBytes(&doc));
        }
    }
    return sum;
}

fn facet(name: []const u8, value: []const u8) fdb.Facet {
    return .{
        .name = .{ .len = @intCast(name.len), .ptr = name.ptr },
        .value = .{ .len = @intCast(value.len), .ptr = value.ptr },
    };
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

fn since(start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(now()).nanoseconds);
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000.0;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

// mean ns per run, after a warmup, running for ~1s
fn bench(ctx: anytype) !u64 {
    return benchFor(ctx, 500 * std.time.ns_per_ms);
}

fn benchFor(ctx: anytype, budget: u64) !u64 {
    var b = ctx;
    var sink: u64 = 0;
    for (0..3) |_| sink +%= try b.run();

    var iters: u64 = 0;
    const start = now();
    var elapsed: u64 = 0;
    while (elapsed < budget) {
        for (0..8) |_| sink +%= try b.run();
        iters += 8;
        elapsed = since(start);
    }
    std.mem.doNotOptimizeAway(sink);
    return elapsed / iters;
}

// ---- memory ----
// Where the process's memory goes with test-db loaded: what the indexes
// allocate through the Zig allocator, what roaring allocates, and what's
// left of the C heap (tidesdb).
const Counting = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: usize = 0,
    count: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn add(self: *Counting, n: usize) void {
        const now_live = self.live.fetchAdd(n, .monotonic) + n;
        if (now_live > self.peak) self.peak = now_live;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.add(len);
        _ = self.count.fetchAdd(1, .monotonic);
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.child.rawResize(buf, alignment, new_len, ra) == false) return false;
        _ = self.live.fetchSub(buf.len, .monotonic);
        self.add(new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(buf, alignment, new_len, ra) orelse return null;
        _ = self.live.fetchSub(buf.len, .monotonic);
        self.add(new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(buf, alignment, ra);
        _ = self.live.fetchSub(buf.len, .monotonic);
        _ = self.count.fetchSub(1, .monotonic);
    }
};

extern "c" fn malloc_usable_size(ptr: ?*anyopaque) usize;
extern "c" fn malloc_trim(pad: usize) c_int;
const Mallinfo2 = extern struct {
    arena: usize,
    ordblks: usize,
    smblks: usize,
    hblks: usize,
    hblkhd: usize,
    usmblks: usize,
    fsmblks: usize,
    uordblks: usize,
    fordblks: usize,
    keepcost: usize,
};
extern "c" fn mallinfo2() Mallinfo2;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fgets(buf: [*]u8, n: c_int, file: *anyopaque) ?[*]u8;
extern "c" fn fclose(file: *anyopaque) c_int;

var roaring_live_bytes: std.atomic.Value(isize) = .init(0);
var roaring_blocks: std.atomic.Value(isize) = .init(0);

fn roaringTrack(ptr: ?*anyopaque, sign: isize) void {
    if (ptr == null) return;
    _ = roaring_live_bytes.fetchAdd(sign * @as(isize, @intCast(malloc_usable_size(ptr))), .monotonic);
    _ = roaring_blocks.fetchAdd(sign, .monotonic);
}
fn rMalloc(n: usize) callconv(.c) ?*anyopaque {
    const ptr = std.c.malloc(n);
    roaringTrack(ptr, 1);
    return ptr;
}
fn rCalloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
    const ptr = std.c.calloc(n, size);
    roaringTrack(ptr, 1);
    return ptr;
}
fn rRealloc(old: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
    roaringTrack(old, -1);
    const ptr = std.c.realloc(old, n);
    roaringTrack(ptr, 1);
    return ptr;
}
fn rAligned(alignment: usize, n: usize) callconv(.c) ?*anyopaque {
    var ptr: ?*anyopaque = null;
    if (std.c.posix_memalign(&ptr, alignment, n) != 0) return null;
    roaringTrack(ptr, 1);
    return ptr;
}
fn rFree(ptr: ?*anyopaque) callconv(.c) void {
    roaringTrack(ptr, -1);
    std.c.free(ptr);
}

// VmRSS, in KB
fn rss() usize {
    const file = fopen("/proc/self/status", "r") orelse return 0;
    defer _ = fclose(file);
    var buf: [256]u8 = undefined;
    while (fgets(&buf, buf.len, file)) |line| {
        const text = std.mem.sliceTo(line[0..buf.len], 0);
        if (std.mem.startsWith(u8, text, "VmRSS:")) {
            var it = std.mem.tokenizeAny(u8, text[6..], " \t\n");
            return std.fmt.parseInt(usize, it.next() orelse return 0, 10) catch 0;
        }
    }
    return 0;
}

fn memLine(label: []const u8, counting: *const Counting) void {
    const info = mallinfo2();
    const roaring: usize = @intCast(roaring_live_bytes.load(.monotonic));
    const c_used = info.uordblks + info.hblkhd;
    std.debug.print("{s:<34} rss {d:>4}MB | zig {d:>6.1}MB in {d:>7} allocs | roaring {d:>5.1}MB in {d:>6} | other C {d:>6.1}MB | C heap free {d:>5.1}MB\n", .{
        label,
        rss() / 1024,
        mb(counting.live.load(.monotonic)),
        counting.count.load(.monotonic),
        mb(roaring),
        roaring_blocks.load(.monotonic),
        mb(c_used -| roaring),
        mb(info.fordblks),
    });
}

fn mb(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn benchMemory() !void {
    fdb.roaring.roaring_init_memory_hook(.{
        .malloc = rMalloc,
        .realloc = rRealloc,
        .calloc = rCalloc,
        .free = rFree,
        .aligned_malloc = rAligned,
        .aligned_free = rFree,
    });

    var counting: Counting = .{ .child = gpa };
    const allocator = counting.allocator();

    memLine("start", &counting);
    db = try fdb.Database.init(io, allocator, .{ .db_path = "test-db", .hierarchy_sep = '/' });
    defer db.deinit();
    memLine("loaded", &counting);
    std.debug.print("{s:<34} zig peak during load {d:.1}MB\n", .{ "", mb(counting.peak) });
    _ = malloc_trim(0);
    memLine("after malloc_trim", &counting);

    const q: Query = .{
        .clauses = &.{
            .{ .name = "category", .values = &.{"snacks"} },
            .{ .name = "diet", .values = &.{"vegetarian"} },
        },
        .facets = &.{
            .{ .name = "category" },
            .{ .name = "brand", .order = .count, .limit = 10 },
            .{ .name = "nutri-score" },
        },
        .limit = 20,
    };
    for (0..2000) |_| {
        var result = try db.query(allocator, q);
        result.deinit();
    }
    memLine("after 2000 queries", &counting);
    describe();
}
