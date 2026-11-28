// Benchmarks queries against test-db (the Open Food Facts export).
//   zig build bench -Doptimize=ReleaseFast
const std = @import("std");
const fdb = @import("facetdb");

const Set = fdb.Index.Set;
const Clause = fdb.Query.Clause;

var io: std.Io = undefined;
var gpa: std.mem.Allocator = undefined;
var db: *fdb.Database = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const only: []const u8 = if (args.len > 1) args[1] else "";

    const t0 = std.Io.Clock.awake.now(io);
    db = try fdb.Database.init(io, gpa, .{ .db_path = "test-db", .hierarchy_sep = '/' });
    defer db.deinit();
    std.debug.print("init: {d}ms\n", .{@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms)});

    // every set, split into brands and everything else
    var brands: std.ArrayList(*Set) = .empty;
    defer brands.deinit(gpa);
    var others: std.ArrayList(*Set) = .empty;
    defer others.deinit(gpa);
    for (&db.indexes.buckets) |*bucket| {
        var it = bucket.map.keyIterator();
        while (it.next()) |set_ptr| {
            const set = set_ptr.*;
            if (std.mem.eql(u8, set.facetName(), "brand")) {
                try brands.append(gpa, set);
            } else {
                try others.append(gpa, set);
            }
        }
    }
    std.mem.sortUnstable(*Set, brands.items, {}, struct {
        fn lessThan(_: void, a: *Set, b: *Set) bool {
            return a.count() > b.count();
        }
    }.lessThan);
    std.debug.print("sets: {d} brands, {d} others\n\n", .{ brands.items.len, others.items.len });

    var top_brands: [20][]const u8 = undefined;
    for (&top_brands, brands.items[0..20]) |*b, set| b.* = set.facetValue();

    const queries = [_]struct { []const u8, []const Clause }{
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
        .{ "OR 20 brands & 1 set", &.{
            .{ .name = "brand", .values = &top_brands },
            .{ .name = "category", .values = &.{"snacks"} },
        } },
        .{ "selective (3 sets)", &.{
            .{ .name = "category", .values = &.{"pantry/stock"} },
            .{ .name = "label", .values = &.{"organic"} },
            .{ .name = "nutri-score", .values = &.{"a"} },
        } },
        .{ "empty early", &.{
            .{ .name = "category", .values = &.{"baby"} },
            .{ .name = "category", .values = &.{"alcohol"} },
            .{ .name = "storage", .values = &.{"shelf-stable"} },
        } },
    };

    if (only.len != 0 and !std.mem.eql(u8, only, "filter")) {} else for (queries) |q| {
        const name, const clauses = q;
        const matches = blk: {
            const r = try fdb.Filter.evaluate(gpa, &db.indexes, clauses) orelse break :blk 0;
            defer r.deinit(gpa);
            break :blk r.count();
        };
        const ns = try bench(Evaluate{ .clauses = clauses });
        std.debug.print("{s:<28} {d:>10} {d:>12}\n", .{ name, matches, ns });
    }

    if (only.len == 0 or std.mem.eql(u8, only, "miss")) {
        const t1 = std.Io.Clock.awake.now(io);
        const list = try db.indexes.getChildren("brand");
        defer list.deinit(gpa);
        std.debug.print("{s:<40} {d:>12}\n", .{ "children(brand) miss, once", t1.durationTo(std.Io.Clock.awake.now(io)).nanoseconds });
    }

    // a children miss (full scan); each iteration needs a new parent
    if (only.len == 0 or std.mem.eql(u8, only, "miss")) std.debug.print("{s:<40} {d:>12}\n", .{ "children cache miss (scan)", try bench(Miss{}) });

    if (std.mem.eql(u8, only, "fwd")) {
        return forwardMatrix(brands.items, others.items);
    }

    // facet panels for a filter result
    const filter: []const Clause = &.{
        .{ .name = "category", .values = &.{"snacks"} },
        .{ .name = "diet", .values = &.{"vegetarian"} },
    };
    const result = (try fdb.Filter.evaluate(gpa, &db.indexes, filter)).?;
    defer result.deinit(gpa);

    if (only.len != 0 and !std.mem.eql(u8, only, "facets")) return;
    {
        var st: fdb.Index.c.roaring_statistics_t = undefined;
        fdb.Index.c.roaring_bitmap_statistics(result.data.roaring, &st);
        std.debug.print("result: containers={d} array={d} bitset={d} run={d} max={d}\n", .{ st.n_containers, st.n_array_containers, st.n_bitset_containers, st.n_run_containers, st.max_value });
        const snacks = db.indexes.get("category\x00snacks").?;
        defer snacks.deinit(gpa);
        fdb.Index.c.roaring_bitmap_statistics(snacks.data.roaring, &st);
        std.debug.print("snacks: containers={d} array={d} bitset={d} run={d}\n", .{ st.n_containers, st.n_array_containers, st.n_bitset_containers, st.n_run_containers });
    }
    std.debug.print("\nfacet counts for {d} matches   {s:>12}\n", .{ result.count(), "ns/op" });
    std.debug.print("{s:<40} {d:>12}\n", .{ "category children (15)", try bench(Children{ .result = result }) });
    std.debug.print("{s:<40} {d:>12}\n", .{ "every non-brand facet value (418)", try bench(CountAll{ .result = result, .sets = others.items }) });
    std.debug.print("{s:<40} {d:>12}\n", .{ "every brand (106K)", try bench(CountAll{ .result = result, .sets = brands.items }) });

}

const Evaluate = struct {
    clauses: []const Clause,
    fn run(self: *@This()) !u64 {
        const r = try fdb.Filter.evaluate(gpa, &db.indexes, self.clauses) orelse return 0;
        defer r.deinit(gpa);
        return r.count();
    }
};

const Children = struct {
    result: *Set,
    fn run(self: *@This()) !u64 {
        const list = try db.indexes.getChildren("category");
        defer list.deinit(gpa);
        var total: u64 = 0;
        for (list.names) |n| {
            const set = db.indexes.get(n) orelse continue;
            defer set.deinit(gpa);
            total += set.intersectCount(self.result);
        }
        return total;
    }
};

const CountAll = struct {
    result: *Set,
    sets: []const *Set,
    fn run(self: *@This()) !u64 {
        var total: u64 = 0;
        for (self.sets) |set| total += set.intersectCount(self.result);
        return total;
    }
};

const Miss = struct {
    i: usize = 0,
    fn run(self: *@This()) !u64 {
        var buf: [32]u8 = undefined;
        self.i += 1;
        const parent = try std.fmt.bufPrint(&buf, "miss{d}", .{self.i});
        const list = try db.indexes.getChildren(parent);
        defer list.deinit(gpa);
        return list.names.len;
    }
};

// mean ns per run, after a warmup, running for ~1s
fn bench(ctx: anytype) !u64 {
    return benchFor(ctx, std.time.ns_per_s);
}

fn benchFor(ctx: anytype, budget: i96) !u64 {
    var b = ctx;
    var sink: u64 = 0;
    for (0..3) |_| sink +%= try b.run();

    var iters: u64 = 0;
    const start = std.Io.Clock.awake.now(io);
    var elapsed: i96 = 0;
    while (elapsed < budget) {
        for (0..8) |_| sink +%= try b.run();
        iters += 8;
        elapsed = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
    }
    std.mem.doNotOptimizeAway(sink);
    return @intCast(@divTrunc(elapsed, iters));
}

const c = fdb.Index.c;

const Forward = struct {
    offsets: []u32, // doc => start into ids, len = max_doc + 2
    ids: []u32,

    // max is the largest doc id in the whole database
    fn init(sets: []const *Set, max: u32) !Forward {
        var total: usize = 0;
        for (sets) |set| {
            total += set.count();
        }
        const offsets = try gpa.alloc(u32, max + 2);
        @memset(offsets, 0);
        var ids_buf: [1024]u32 = undefined;
        var it: c.roaring_uint32_iterator_t = undefined;
        for (sets) |set| {
            c.roaring_iterator_init(set.data.roaring, &it);
            while (true) {
                const n = c.roaring_uint32_iterator_read(&it, &ids_buf, ids_buf.len);
                if (n == 0) break;
                for (ids_buf[0..n]) |doc| offsets[doc + 1] += 1;
            }
        }
        for (1..offsets.len) |i| offsets[i] += offsets[i - 1];
        const ids = try gpa.alloc(u32, total);
        const fill = try gpa.dupe(u32, offsets);
        defer gpa.free(fill);
        for (sets, 0..) |set, facet| {
            c.roaring_iterator_init(set.data.roaring, &it);
            while (true) {
                const n = c.roaring_uint32_iterator_read(&it, &ids_buf, ids_buf.len);
                if (n == 0) break;
                for (ids_buf[0..n]) |doc| {
                    ids[fill[doc]] = @intCast(facet);
                    fill[doc] += 1;
                }
            }
        }
        return .{ .offsets = offsets, .ids = ids };
    }

    fn bytes(self: *const Forward) usize {
        return (self.offsets.len + self.ids.len) * 4;
    }

    fn deinit(self: *Forward) void {
        gpa.free(self.offsets);
        gpa.free(self.ids);
    }
};

const CountForward = struct {
    result: *Set,
    fwd: *Forward,
    counts: []u32,

    fn run(self: *@This()) !u64 {
        @memset(self.counts, 0);
        var docs: [1024]u32 = undefined;
        var it: c.roaring_uint32_iterator_t = undefined;
        c.roaring_iterator_init(self.result.data.roaring, &it);
        while (true) {
            const n = c.roaring_uint32_iterator_read(&it, &docs, docs.len);
            if (n == 0) break;
            for (docs[0..n]) |doc| {
                for (self.fwd.ids[self.fwd.offsets[doc]..self.fwd.offsets[doc + 1]]) |f| self.counts[f] += 1;
            }
        }
        return self.counts[0];
    }
};

fn lessThanName(_: void, a: *Set, b: *Set) bool {
    return std.mem.lessThan(u8, a.name(), b.name());
}

fn indexOfName(sets: []const *Set, name: []const u8) ?u32 {
    for (sets, 0..) |set, i| {
        if (std.mem.eql(u8, set.name(), name)) return @intCast(i);
    }
    return null;
}

fn forwardMatrix(brands: []const *Set, others: []const *Set) !void {
    const t0 = std.Io.Clock.awake.now(io);

    // global: every set, ids ordered by name so a facet's ids are contiguous
    const all = try gpa.alloc(*Set, brands.len + others.len);
    defer gpa.free(all);
    @memcpy(all[0..brands.len], brands);
    @memcpy(all[brands.len..], others);
    std.mem.sortUnstable(*Set, all, {}, lessThanName);
    var max: u32 = 0;
    for (all) |set| max = @max(max, c.roaring_bitmap_maximum(set.data.roaring));
    var global = try Forward.init(all, max);
    defer global.deinit();
    const global_counts = try gpa.alloc(u32, all.len);
    defer gpa.free(global_counts);

    // per facet name
    var by_name: std.StringArrayHashMapUnmanaged(std.ArrayList(*Set)) = .empty;
    defer {
        for (by_name.values()) |*l| l.deinit(gpa);
        by_name.deinit(gpa);
    }
    for (all) |set| {
        const gop = try by_name.getOrPut(gpa, set.facetName());
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(gpa, set);
    }
    const PerName = struct { name: []const u8, sets: []const *Set, fwd: Forward, counts: []u32 };
    var per_name: std.ArrayList(PerName) = .empty;
    defer {
        for (per_name.items) |*p| {
            p.fwd.deinit();
            gpa.free(p.counts);
        }
        per_name.deinit(gpa);
    }
    for (by_name.keys(), by_name.values()) |name, list| {
        try per_name.append(gpa, .{ .name = name, .sets = list.items, .fwd = try Forward.init(list.items, max), .counts = try gpa.alloc(u32, list.items.len) });
    }
    std.debug.print("forward indexes built in {d}ms\n", .{@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms)});
    std.debug.print("  global: {d} postings, {d}MB\n", .{ global.ids.len, global.bytes() / 1024 / 1024 });
    var per_name_bytes: usize = 0;
    for (per_name.items) |p| per_name_bytes += p.fwd.bytes();
    std.debug.print("  per name ({d}): {d}MB total\n", .{ per_name.items.len, per_name_bytes / 1024 / 1024 });

    var brand_index: usize = 0;
    var category_index: usize = 0;
    for (per_name.items, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, "brand")) brand_index = i;
        if (std.mem.eql(u8, p.name, "category")) category_index = i;
    }

    // ids of the 15 top-level categories, in the category index and the global one
    const top = try db.indexes.getChildren("category");
    defer top.deinit(gpa);
    const top_local = try gpa.alloc(u32, top.names.len);
    defer gpa.free(top_local);
    const top_global = try gpa.alloc(u32, top.names.len);
    defer gpa.free(top_global);
    for (top.names, top_local, top_global) |n, *l, *g| {
        l.* = indexOfName(per_name.items[category_index].sets, n).?;
        g.* = indexOfName(all, n).?;
    }

    const filters = [_]struct { []const u8, []const Clause }{
        .{ "selective", &.{ .{ .name = "category", .values = &.{"pantry/stock"} }, .{ .name = "label", .values = &.{"organic"} }, .{ .name = "nutri-score", .values = &.{"a"} } } },
        .{ "organic & nutri:a", &.{ .{ .name = "label", .values = &.{"organic"} }, .{ .name = "nutri-score", .values = &.{"a"} } } },
        .{ "snacks & vegetarian", &.{ .{ .name = "category", .values = &.{"snacks"} }, .{ .name = "diet", .values = &.{"vegetarian"} } } },
        .{ "3 large sets", &.{ .{ .name = "category", .values = &.{"pantry"} }, .{ .name = "storage", .values = &.{"shelf-stable"} }, .{ .name = "processing", .values = &.{"ultra-processed"} } } },
        .{ "vegetarian", &.{.{ .name = "diet", .values = &.{"vegetarian"} }} },
        .{ "nutri-score a-e", &.{.{ .name = "nutri-score", .values = &.{ "a", "b", "c", "d", "e" } }} },
    };

    const budget = 300 * std.time.ns_per_ms;
    std.debug.print("\nµs per query. set = intersectCount per candidate, fwd = forward index (incl. clearing counters)\n", .{});
    std.debug.print("{s:<20} {s:>7} | {s:>9} {s:>9} {s:>9} | {s:>9} {s:>9} {s:>9} | {s:>9} | {s:>9}\n", .{ "R", "|R|", "set:cat15", "set:418", "set:brand", "name:cat", "name:418", "name:brand", "global:all", "top10" });
    for (filters) |f| {
        const r = (try fdb.Filter.evaluate(gpa, &db.indexes, f[1])).?;
        defer r.deinit(gpa);

        const set_cat = try benchFor(Children{ .result = r }, budget);
        const set_418 = try benchFor(CountAll{ .result = r, .sets = others }, budget);
        const set_brand = try benchFor(CountAll{ .result = r, .sets = brands }, budget);

        const cat = &per_name.items[category_index];
        const name_cat = try benchFor(CountPanel{ .result = r, .fwd = &cat.fwd, .counts = cat.counts, .read = top_local }, budget);

        var non_brand: std.ArrayList(CountForward) = .empty;
        defer non_brand.deinit(gpa);
        for (per_name.items, 0..) |*p, i| {
            if (i == brand_index) continue;
            try non_brand.append(gpa, .{ .result = r, .fwd = &p.fwd, .counts = p.counts });
        }
        const name_418 = try benchFor(CountMany{ .parts = non_brand.items }, budget);

        const b = &per_name.items[brand_index];
        const name_brand = try benchFor(CountForward{ .result = r, .fwd = &b.fwd, .counts = b.counts }, budget);

        const global_all = try benchFor(CountForward{ .result = r, .fwd = &global, .counts = global_counts }, budget);

        // brand counts for this R are left in b.counts by the last run
        const top10 = try benchFor(TopN{ .counts = b.counts }, budget);

        std.debug.print("{s:<20} {d:>7} | {d:>9.1} {d:>9.1} {d:>9.1} | {d:>9.1} {d:>9.1} {d:>9.1} | {d:>9.1} | {d:>9.1}\n", .{
            f[0],                     r.count(),
            us(set_cat),              us(set_418),
            us(set_brand),            us(name_cat),
            us(name_418),             us(name_brand),
            us(global_all),           us(top10),
        });
    }
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000.0;
}

const CountPanel = struct {
    result: *Set,
    fwd: *Forward,
    counts: []u32,
    read: []const u32,
    fn run(self: *@This()) !u64 {
        var inner = CountForward{ .result = self.result, .fwd = self.fwd, .counts = self.counts };
        _ = try inner.run();
        var total: u64 = 0;
        for (self.read) |i| total += self.counts[i];
        return total;
    }
};

const CountMany = struct {
    parts: []CountForward,
    fn run(self: *@This()) !u64 {
        var total: u64 = 0;
        for (self.parts) |*p| total += try p.run();
        return total;
    }
};

const TopN = struct {
    counts: []const u32,
    fn run(self: *@This()) !u64 {
        // top 10 by count, ties by index: kept sorted descending
        var top: [10]struct { count: u32, i: u32 } = @splat(.{ .count = 0, .i = 0 });
        for (self.counts, 0..) |n, i| {
            if (n <= top[9].count) continue;
            var j: usize = 9;
            while (j > 0 and top[j - 1].count < n) : (j -= 1) top[j] = top[j - 1];
            top[j] = .{ .count = n, .i = @intCast(i) };
        }
        var total: u64 = 0;
        for (top) |t| total += t.count;
        return total;
    }
};
