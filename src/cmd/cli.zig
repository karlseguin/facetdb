const std = @import("std");
const fdb = @import("facetdb");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var db = try fdb.Database.init(io, gpa, .{
        .db_path = "test-db",
    });
    defer db.deinit();

    const f1 = Facet{ .name = "category", .value = "tea/green" };
    const facets = [_]fdb.Facet{f1.toC()};
    try db.insertDocument(9001, .{
        .len = @intCast(facets.len),
        .ptr = facets[0..].ptr,
    });

    try db.update();

    {
        const idx1 = fdb.Index.init();
        defer idx1.deinit();

        for (0..100000) |i| {
            idx1.add(@intCast(i));
        }

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const serialized = try idx1.serialize(arena.allocator());
        try db.storage.insertIndex("idx-1", serialized);
    }

    {
        const idx2 = fdb.Index.init();
        defer idx2.deinit();

        for (0..100000) |i| {
            if (i % 3 == 0) {
                continue;
            }
            idx2.add(@intCast(i));
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const serialized = try idx2.serialize(arena.allocator());
        try db.storage.insertIndex("idx-2", serialized);
    }

    const idx1 = (try db.getIndex("idx-1")).?;
    const idx2 = (try db.getIndex("idx-2")).?;

    const C: usize = 10000;
    const start = std.Io.Clock.Timestamp.now(init.io, .real);
    for (0..C) |_| {
        if (idx1.intersectCount(idx2) != 66666) {
            std.debug.print("{d}\n", .{idx1.intersectCount(idx2)});
            return error.Fail;
        }
    }
    const end = std.Io.Clock.Timestamp.now(init.io, .real);
    std.debug.print("{d} {d}\n", .{ idx1.intersectCount(idx2), @divTrunc(end.raw.toNanoseconds() - start.raw.toNanoseconds(), C) });
}

const Facet = struct {
    name: []const u8,
    value: []const u8,

    fn toC(self: Facet) fdb.Facet {
        return .{
            .name = .{ .len = @intCast(self.name.len), .ptr = self.name.ptr },
            .value = .{ .len = @intCast(self.value.len), .ptr = self.value.ptr },
        };
    }
};
