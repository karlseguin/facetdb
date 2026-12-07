// Reads documents from stdin and inserts them into a facetdb database.
//
//   <id>\t<name>:<value>\t<name>:<value>...\n
//
//   node scripts/off/export.mjs ~/code/karl/openfoodfacts-products.jsonl | zig build import -Doptimize=ReleaseFast -- off-db [batch]
//
// With --text, the database is opened as one with text (see off.zig and
// export.mjs --text), so that its text fields aren't indexed as sets:
//
//   node scripts/off/export.mjs ~/code/karl/openfoodfacts-products.jsonl --text | zig build import -Doptimize=ReleaseFast -- off-text-db --text
//
// Documents are queued 1000 at a time (Database.changes), and db.update() is
// called every `batch` documents (default 50000) and once at the end, so the
// pending queue and each update stay bounded.
const std = @import("std");
const fdb = @import("facetdb");
const off = @import("off.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: import <db_path> [batch] [--text]\n", .{});
        std.process.exit(1);
    }
    var batch: usize = 50_000;
    var with_text = false;
    for (args[2..]) |arg| {
        if (std.mem.eql(u8, arg, "--text")) {
            with_text = true;
        } else {
            batch = try std.fmt.parseInt(usize, arg, 10);
        }
    }

    var db = try fdb.Database.init(io, gpa, if (with_text) off.textConfig(args[1]) else .{ .db_path = args[1] });
    defer db.deinit();

    var buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const reader = &stdin.interface;

    var facets: std.ArrayList(fdb.Facet) = .empty;
    defer facets.deinit(gpa);

    var changes = db.changes();
    defer changes.deinit();

    const started = std.Io.Clock.awake.now(io);
    var count: usize = 0;
    var line_no: usize = 0;

    while (try reader.takeDelimiter('\n')) |line| {
        line_no += 1;
        if (line.len == 0) continue;

        var it = std.mem.splitScalar(u8, line, '\t');
        const id = std.fmt.parseInt(u32, it.first(), 10) catch {
            std.debug.print("line {d}: invalid id\n", .{line_no});
            return error.InvalidInput;
        };

        // facets point into `line`, insert copies them before the next
        // takeDelimiter invalidates the buffer
        facets.clearRetainingCapacity();
        while (it.next()) |tag| {
            const sep = std.mem.indexOfScalar(u8, tag, ':') orelse {
                std.debug.print("line {d}: tag without ':' {s}\n", .{ line_no, tag });
                continue;
            };
            const name = tag[0..sep];
            const value = tag[sep + 1 ..];
            try facets.append(gpa, .{
                .name = .{ .len = @intCast(name.len), .ptr = name.ptr },
                .value = .{ .len = @intCast(value.len), .ptr = value.ptr },
            });
        }

        try changes.insert(id, .{ .len = @intCast(facets.items.len), .ptr = facets.items.ptr }, null);
        count += 1;
        if (changes.len() == 1000) {
            try changes.commit();
        }

        if (count % batch == 0) {
            try changes.commit();
            try db.update();
            std.debug.print("\r{d} documents  {d}s   ", .{ count, elapsed(io, started) });
        }
    }

    try changes.commit();
    try db.update();
    std.debug.print("\rimported {d} documents in {d}s\n", .{ count, elapsed(io, started) });
}

fn elapsed(io: std.Io, started: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_s));
}
