// Browses a facet of an existing database.
//
//   zig build run -- <db_path> <facet> [value]
//
// Lists the direct children of <value> (the facet's top level when omitted),
// with their document counts. When <value> is given, also prints how many
// documents match it.
const std = @import("std");
const fdb = @import("facetdb");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: facetdb <db_path> <facet> [value]\n", .{});
        std.process.exit(1);
    }
    const name = args[2];
    const value: []const u8 = if (args.len > 3) args[3] else "";

    var db = try fdb.Database.init(io, gpa, .{
        .db_path = args[1],
        .hierarchy_sep = '/',
    });
    defer db.deinit();

    if (value.len > 0) {
        var result = try db.query(gpa, .{
            .clauses = &.{.{ .name = name, .values = &.{value} }},
        });
        defer result.deinit();
        std.debug.print("{s}:{s} matches {d} documents\n", .{ name, value, result.total });
    }

    var it = try db.children(name, value);
    defer it.deinit();
    while (it.next()) |facet| {
        std.debug.print("{s}:{s} => {d}\n", .{ facet.name, facet.value, facet.count });
    }
}
