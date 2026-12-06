// Full text search against an Open Food Facts database with text (see
// off.zig and import.zig's --text).
//
//   zig build search -Doptimize=ReleaseFast -- off-text-db "chicken soup" "alcohol" ...
//
// With no queries, they're read from stdin, one per line. A result's title is
// shown as its analyzed words: "!" marks a negated one. Clauses follow the
// text, each after a "|": "chocolate | category:sweets/gum".
const std = @import("std");
const fdb = @import("facetdb");
const off = @import("off.zig");

const Io = std.Io;

var io: Io = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: search <db_path> [query...]\n", .{});
        std.process.exit(1);
    }

    const t0 = now();
    var db = try fdb.Database.init(io, gpa, off.textConfig(args[1]));
    defer db.deinit();
    const snapshot = db.current.get();
    const trigrams = if (snapshot.find(fdb.text.facet)) |id| snapshot.children(id).len else 0;
    std.debug.print("opened {d} documents in {d:.0}ms: {d} slots, {d} of them trigrams\n", .{ snapshot.docCount(), ms(since(t0)), snapshot.slot_len, trigrams });

    if (args.len > 2) {
        for (args[2..]) |q| try search(gpa, db, q);
        return;
    }
    var buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        const q = std.mem.trim(u8, line, " \r\t");
        if (q.len > 0) try search(gpa, db, q);
    }
}

fn search(gpa: std.mem.Allocator, db: *fdb.Database, line: []const u8) !void {
    var clauses: std.ArrayList(fdb.Query.Clause) = .empty;
    defer clauses.deinit(gpa);
    var values: [16][1][]const u8 = undefined;
    var parts = std.mem.splitScalar(u8, line, '|');
    const text = std.mem.trim(u8, parts.first(), " ");
    while (parts.next()) |part| {
        const clause = std.mem.trim(u8, part, " ");
        const colon = std.mem.indexOfScalar(u8, clause, ':') orelse return error.InvalidClause;
        if (clauses.items.len == values.len) return error.TooManyClauses;
        values[clauses.items.len] = .{clause[colon + 1 ..]};
        try clauses.append(gpa, .{ .name = clause[0..colon], .values = &values[clauses.items.len] });
    }

    const q: fdb.Query = .{
        .text = text,
        .clauses = clauses.items,
        .limit = 15,
        .facets = &.{.{ .name = "category", .order = .count, .limit = 5 }},
    };
    var result = try db.query(gpa, q);
    defer result.deinit();

    // the mean of a few runs: a page of results, and only the counts
    const runs = 10;
    var page_ns: u64 = 0;
    var counts_ns: u64 = 0;
    for (0..runs) |_| {
        var t0 = now();
        var r = try db.query(gpa, q);
        page_ns += since(t0);
        r.deinit();
        var counts_only = q;
        counts_only.limit = 0;
        t0 = now();
        r = try db.query(gpa, counts_only);
        counts_ns += since(t0);
        r.deinit();
    }

    std.debug.print("\n== {s}: {d} matches{s} ({d:.2}ms, {d:.2}ms counts only). Categories:", .{ line, result.total, if (result.partial) " (partial)" else "", ms(page_ns / runs), ms(counts_ns / runs) });
    for (result.facets[0].values) |v| std.debug.print(" {s}={d}", .{ v.value, v.count });
    std.debug.print("\n", .{});

    const snapshot = result.snapshot;
    for (result.docs) |doc| {
        var title: std.ArrayList(u8) = .empty;
        defer title.deinit(gpa);
        var words: fdb.text.Words = .init(snapshot.docText(doc));
        while (words.next()) |w| {
            if (w.field != 0) break;
            if (title.items.len != 0) try title.append(gpa, ' ');
            if (w.neg) try title.append(gpa, '!');
            try title.appendSlice(gpa, w.text);
        }
        std.debug.print("  {s:<60.60} | {s}\n", .{ title.items, category(snapshot, doc) });
    }
}

// The document's deepest category
fn category(snapshot: *const fdb.Snapshot, doc: u32) []const u8 {
    var best: []const u8 = "";
    for (snapshot.forward.get(doc)) |id| {
        const set = snapshot.set(id);
        if (std.mem.eql(u8, set.facetName(), "category") and set.facetValue().len > best.len) {
            best = set.facetValue();
        }
    }
    return best;
}

fn now() Io.Timestamp {
    return Io.Clock.awake.now(io);
}

fn since(start: Io.Timestamp) u64 {
    return @intCast(start.durationTo(now()).nanoseconds);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}
