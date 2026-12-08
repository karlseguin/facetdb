const std = @import("std");

const fts = @import("text.zig");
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
// Full text search (see text.zig): only documents that match every word or,
// when the clauses leave none of those, any word (Result.partial), as if it
// were another clause.
// Results are ranked: documents that match every word first, then those that
// are what the query names. Within that, the best matches come first or,
// with a sort, the sort's order. Text without words to search for ("the")
// is ignored. Without Config.text_fields, it's an error (NoTextFields).
text: []const u8 = "",

// What identifies each document in the result: Result.docs (and keys), or
// also Result.payloads.
results: Results = .ids,
// Result.json too: the whole result as one JSON object (see json.zig).
format: Format = .structs,

// Force how to sorts/counts/searches text. Used for testing
sorting: Sorting = .auto,
counting: Counting = .auto,
judging: fts.Judging = .auto,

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

pub const Results = enum {
    ids,
    payloads,
};

pub const Format = enum {
    structs,
    // Payloads in JSON need a JSON Config.payload_mode (error.PayloadsNotJson)
    json,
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
    // Query.results == .payloads: the payload of each of docs, null when it
    // has none. At most fdb.max_result_len bytes in all
    // (error.ResultTooLarge). Payloads are read after the query: an update since this
    // generation can make one newer, or missing. Set by the Database.
    payloads: []const ?[]const u8 = &.{},
    // Query.format == .json (set by the Database)
    json: []const u8 = "",
    facets: []const Panel, // One per Query.facets, in the same order
    generation: u64,
    // No document matched every word of Query.text, these match some of them
    partial: bool = false,
    // Query.text had no words to search for ("the", "a"): it was ignored, as
    // if there was no text
    text_ignored: bool = false,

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
        .schema = schema,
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
        if (clause.name.len == 0 and schema.reservesEmptyName()) {
            // The empty name is the text index's facet, which isn't for clauses.
            return error.InvalidFacetName;
        }
        set.* = try exec.evaluateClause(clause);
    }

    var text_ignored = false;
    if (q.text.len != 0) {
        if (schema.text_fields.len == 0) {
            // ignoring it would look like everything matched
            return error.NoTextFields;
        }
        exec.text_within = try exec.textWithin();
        exec.text_all_searcher = .init(allocator, exec.scratch, snapshot, schema, .{ .rank = q.limit != 0, .within = exec.text_within, .judging = q.judging });
        if (try exec.text_all_searcher.?.search(q.text)) |found| {
            exec.text_all = found;
            exec.text_all_set = try exec.own(found.matches);
        } else {
            text_ignored = true;
        }
    }
    const main = try exec.intersect(null);
    const matches = main.set;
    if (main.any) {
        exec.text_main = &exec.text_any_searcher.?;
    } else if (exec.text_all != null) {
        exec.text_main = &exec.text_all_searcher.?;
    }

    return .{
        .total = matches.count,
        .docs = try exec.page(arena.allocator(), matches, sorted),
        .facets = try exec.panels(arena.allocator(), matches),
        .generation = snapshot.generation,
        // partial says what the matches are: there are none to say it of
        .partial = matches.count != 0 and (main.any or (if (exec.text_all) |r| r.partial else false)),
        .text_ignored = text_ignored,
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
    schema: *const Snapshot.Schema,
    // Query.text: the documents with every word (or, when none has them all,
    // with any word) ...
    text_all: ?fts.Result = null,
    text_all_set: ?*const Set = null,
    text_all_searcher: ?fts.Searcher = null,
    // The documents every count is of, if the clauses leave out some (see
    // textWithin): the text search only looks at these.
    text_within: ?*const Set = null,
    // ... and with any word, for when the clauses leave none of the former
    // (see intersect). Searched for when needed.
    text_any_set: ?*const Set = null,
    text_any_searcher: ?fts.Searcher = null,
    // the search the result's documents are from, which ranks them
    text_main: ?*const fts.Searcher = null,

    const Base = struct {
        name: []const u8,
        set: *const Set,
    };

    fn deinit(self: *Exec) void {
        for (self.owned.items) |set| {
            set.destroy(self.gpa);
        }
        if (self.text_all_searcher) |*searcher| {
            searcher.deinit();
        }
        if (self.text_any_searcher) |*searcher| {
            searcher.deinit();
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

    const Intersection = struct {
        set: *const Set,
        // the text's documents with any word (see intersect)
        any: bool = false,
    };

    // Every clause but the facet `without`'s, and Query.text: the documents
    // with every word or, when the clauses leave none of those, with any.
    // Each panel decides this on its own, so that a value's count is what
    // selecting it gives.
    fn intersect(self: *Exec, without: ?[]const u8) !Intersection {
        const all = try self.intersectClauses(without, self.text_all_set);
        const found = self.text_all orelse return .{ .set = all };
        // with fewer words, or none with all of them, it's already any
        if (all.count != 0 or found.partial or found.matches.count == 0 or found.words < 2) {
            return .{ .set = all };
        }
        const any = try self.textAny() orelse return .{ .set = all };
        return .{ .set = try self.intersectClauses(without, any), .any = true };
    }

    // The clauses that every count has: those of facets without a
    // disjunctive panel, which is counted without its own (see baseWithout).
    // No document outside of them is in the results or in a count, so the
    // text search can leave them out, which is exact: whether a document is a
    // hit doesn't depend on the others. null when there are none.
    fn textWithin(self: *Exec) !?*const Set {
        const sets = try self.scratch.alloc(*const Set, self.clause_sets.len);
        var len: usize = 0;
        clauses: for (self.q.clauses, self.clause_sets) |clause, set| {
            for (self.q.facets) |facet| {
                if (facet.disjunctive and std.mem.eql(u8, facet.name, clause.name)) {
                    continue :clauses;
                }
            }
            sets[len] = set;
            len += 1;
        }
        if (len == 0) {
            return null;
        }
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

    fn textAny(self: *Exec) !?*const Set {
        if (self.text_any_searcher == null) {
            self.text_any_searcher = .init(self.gpa, self.scratch, self.snapshot, self.schema, .{ .rank = self.q.limit != 0, .any = true, .within = self.text_within, .judging = self.q.judging });
            if (try self.text_any_searcher.?.search(self.q.text)) |found| {
                self.text_any_set = try self.own(found.matches);
            }
        }
        return self.text_any_set;
    }

    // Every clause AND'd, except the ones for the facet `without`, and the
    // text's set.
    fn intersectClauses(self: *Exec, without: ?[]const u8, text_set: ?*const Set) !*const Set {
        const sets = try self.scratch.alloc(*const Set, self.clause_sets.len + 1);
        var len: usize = 0;
        if (text_set) |set| {
            sets[0] = set;
            len = 1;
        }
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

        if (self.text_main) |searcher| {
            try self.rank(searcher, matches, sorted, docs);
            return docs;
        }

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
                if (matches == self.snapshot.all) {
                    // Nothing to test, and the leaves before the page are
                    // skipped whole.
                    break :blk true;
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

    // The matches by tier, then the sort or score. Only they are ranked, not
    // everything the text found: the clauses can leave a few of thousands.
    fn rank(self: *Exec, searcher: *const fts.Searcher, matches: *const Set, sorted: ?*const Sorted, out: []u32) !void {
        const docs = try self.scratch.alloc(u32, matches.count);
        std.debug.assert(matches.range(0, docs) == docs.len);
        const hits = try self.scratch.alloc(fts.Hit, docs.len);
        try searcher.rank(docs, hits);

        const desc = if (self.q.sort) |s| s.desc else false;
        const keys = try self.scratch.alloc(u128, docs.len);
        for (keys, hits) |*key, hit| {
            key.* = rankKey(hit, if (sorted) |index| index.get(hit.doc) else null, desc);
        }
        const top = selectRange(u128, keys, self.q.offset, self.q.offset + out.len, {}, std.sort.asc(u128));
        for (top, out) |key, *doc| {
            doc.* = rankKeyDoc(key, sorted != null and desc);
        }
    }

    // Where a hit is in the results, as a number (the smallest is first), so
    // that picking a page out of thousands of hits compares numbers. From the
    // highest bits: the tier (fts.Hit.tierOrder), then the sort's order
    // (Entry.before) or, without one, the best score, then the lowest id.
    //   8 bits: the words it doesn't have
    //   1 bit: it isn't what the query names
    //   1 bit: it has no value to sort by
    //   64 bits: the value or the score
    //   32 bits: the document
    fn rankKey(hit: fts.Hit, value: ?f64, desc: bool) u128 {
        const tier: u128 = (@as(u128, std.math.maxInt(u8) - hit.covered) << 1) | @intFromBool(hit.isa == false);
        var missing = false;
        var order: u64 = 0;
        var doc = hit.doc;
        if (value) |v| {
            if (Sorted.isMissing(v)) {
                missing = true;
            } else if (desc) {
                order = ~ordered(v);
                doc = ~doc;
            } else {
                order = ordered(v);
            }
        } else {
            order = ~ordered(hit.score);
        }
        return (tier << 97) | (@as(u128, @intFromBool(missing)) << 96) | (@as(u128, order) << 32) | doc;
    }

    fn rankKeyDoc(key: u128, desc: bool) u32 {
        const doc: u32 = @truncate(key);
        const missing = key & (1 << 96) != 0;
        return if (desc and missing == false) ~doc else doc;
    }

    // A number (not NaN) as an integer with the same order. -0 is 0.
    fn ordered(value: f64) u64 {
        const bits: u64 = @bitCast(value + 0.0);
        return if (bits >> 63 != 0) ~bits else bits | (1 << 63);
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

        // When every document matches, so does a whole leaf: the ones before
        // the page are skipped by their length, which makes a deep page cost
        // what the first one does.
        const every = matches == self.snapshot.all;

        const leaves = index.leaves;
        if (self.q.sort.?.desc) {
            var l = leaves.len;
            while (l != 0) {
                l -= 1;
                const docs = leaves[l].slice();
                if (every and collector.skip >= docs.len) {
                    collector.skip -= docs.len;
                    continue;
                }
                var i = docs.len;
                while (i != 0) {
                    i -= 1;
                    if ((every or matches.contains(docs[i])) and collector.add(docs[i]) == false) {
                        return;
                    }
                }
            }
        } else {
            for (leaves) |leaf| {
                const docs = leaf.slice();
                if (every and collector.skip >= docs.len) {
                    collector.skip -= docs.len;
                    continue;
                }
                for (docs) |doc| {
                    if ((every or matches.contains(doc)) and collector.add(doc) == false) {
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

        const wanted = self.q.offset + out.len;
        if (wanted * 8 >= matches.count) {
            return self.gatherAll(matches, index, out);
        }

        // The first offset + limit entries, as a heap with the last of them
        // at the root.
        const heap = try self.scratch.alloc(Entry, wanted);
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

    // A deep page: the heap would hold a good part of the matches, and every
    // one that gets in costs a sift. So every match is looked up, and the
    // page is selected out of them, which is linear (measured on 8.8K
    // matches, the 300th page of 24: 450us as a heap, 35us selected).
    fn gatherAll(self: *Exec, matches: *const Set, index: *const Sorted, out: []u32) !void {
        const entries = try self.scratch.alloc(Entry, matches.count);
        var len: usize = 0;

        var buf: [512]u32 = undefined;
        var it = matches.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) {
                break;
            }
            for (docs, entries[len..][0..docs.len]) |doc, *entry| {
                entry.* = .{ .value = index.get(doc), .doc = doc };
            }
            len += docs.len;
        }
        std.debug.assert(len == entries.len);

        const page_entries = selectRange(Entry, entries, self.q.offset, self.q.offset + out.len, self.q.sort.?.desc, Entry.before);
        for (page_entries, out) |entry, *doc| {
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
                set = (try self.intersect(name)).set;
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

// items[start..end] of what sorting items would give, without sorting all of
// them: a common word matches 100K documents, a page is 24. Reorders items.
pub fn selectRange(comptime T: type, items: []T, start: usize, end: usize, ctx: anytype, comptime before: fn (@TypeOf(ctx), T, T) bool) []T {
    std.debug.assert(start <= end and end <= items.len);
    splitAt(T, items, start, ctx, before);
    splitAt(T, items[start..], end - start, ctx, before);
    const range = items[start..end];
    std.mem.sortUnstable(T, range, ctx, before);
    return range;
}

// Reorders items so that none of items[n..] is before any of items[0..n]
// (quickselect, linear on average).
fn splitAt(comptime T: type, items: []T, n: usize, ctx: anytype, comptime before: fn (@TypeOf(ctx), T, T) bool) void {
    if (n == 0 or n >= items.len) {
        return;
    }
    // What belongs at n is within items[lo..hi + 1].
    var lo: isize = 0;
    var hi: isize = @intCast(items.len - 1);
    const k: isize = @intCast(n);
    while (lo < hi) {
        // The median of three, so that sorted or reversed items (documents
        // are gathered by id, which values often follow) split in half.
        const pivot = blk: {
            const a = items[@intCast(lo)];
            const b = items[@intCast(lo + @divFloor(hi - lo, 2))];
            const c = items[@intCast(hi)];
            if (before(ctx, a, b)) {
                if (before(ctx, b, c)) break :blk b;
                break :blk if (before(ctx, a, c)) c else a;
            }
            if (before(ctx, a, c)) break :blk a;
            break :blk if (before(ctx, b, c)) c else b;
        };
        var i = lo;
        var j = hi;
        while (i <= j) {
            while (before(ctx, items[@intCast(i)], pivot)) i += 1;
            while (before(ctx, pivot, items[@intCast(j)])) j -= 1;
            if (i <= j) {
                std.mem.swap(T, &items[@intCast(i)], &items[@intCast(j)]);
                i += 1;
                j -= 1;
            }
        }
        // items[lo..j + 1] <= pivot <= items[i..hi + 1], and what's between
        // them is the pivot's equals.
        if (j < k) lo = i;
        if (k < i) hi = j;
    }
}

const testing = @import("testing.zig");
test "query: rankKey orders like the tier, then the sort or score" {
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();

    const values = [_]f64{ -2.5, -0.0, 0, 1, 1.5, 300, Sorted.missing };
    const scores = [_]f32{ -0.25, 0, 0.5, 4, 9.75 };
    for (0..5000) |_| {
        var hits: [2]fts.Hit = undefined;
        var sort_values: [2]f64 = undefined;
        for (&hits, &sort_values) |*hit, *value| {
            hit.* = .{
                .doc = random.uintLessThan(u32, 4),
                .covered = random.uintLessThan(u8, 3),
                .isa = random.boolean(),
                .score = scores[random.uintLessThan(usize, scores.len)],
            };
            value.* = values[random.uintLessThan(usize, values.len)];
        }
        if (hits[0].doc == hits[1].doc) {
            continue;
        }
        const a, const b = hits;
        const tier = fts.Hit.tierOrder(a, b);

        // by score
        const by_score = switch (tier) {
            .lt => true,
            .gt => false,
            .eq => if (a.score != b.score) a.score > b.score else a.doc < b.doc,
        };
        try testing.expectEqual(by_score, Exec.rankKey(a, null, false) < Exec.rankKey(b, null, false));
        try testing.expectEqual(a.doc, Exec.rankKeyDoc(Exec.rankKey(a, null, false), false));

        // by a sort field
        for ([_]bool{ false, true }) |desc| {
            const by_value = switch (tier) {
                .lt => true,
                .gt => false,
                .eq => Exec.Entry.before(desc, .{ .value = sort_values[0], .doc = a.doc }, .{ .value = sort_values[1], .doc = b.doc }),
            };
            const key_a = Exec.rankKey(a, sort_values[0], desc);
            const key_b = Exec.rankKey(b, sort_values[1], desc);
            try testing.expectEqual(by_value, key_a < key_b);
            try testing.expectEqual(a.doc, Exec.rankKeyDoc(key_a, desc));
        }
    }
}
