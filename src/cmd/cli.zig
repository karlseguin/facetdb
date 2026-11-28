const std = @import("std");
const fdb = @import("facetdb");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var db = try fdb.Database.init(io, gpa, .{
        .db_path = "test-db",
        .hierarchy_sep = '/',
    });
    defer db.deinit();

    // const f1 = Facet{ .name = "category", .value = "tea/green" };
    // const facets = [_]fdb.Facet{f1.toC()};
    // try db.insertDocument(9001, .{
    //     .len = @intCast(facets.len),
    //     .ptr = facets[0..].ptr,
    // });

    // try db.update();
    // var q = fdb.Query{
    //     .clauses = &.{.{
    //         .name = "category",
    //         .values = &.{"tea/green"},
    //     }},
    // };
    // try db.query(&q);

    // {
    //     var it = try db.getFacets(.{});
    //     defer it.deinit();

    //     while (it.next()) |facet| {
    //         std.debug.print("{s}:{s} => {d}\n", .{ facet.name, facet.value, facet.count });
    //     }
    // }

    {
        var it = try db.children("category", "");
        defer it.deinit();
        while (it.next()) |facet| {
            std.debug.print("{s}:{s} => {d}\n", .{ facet.name, facet.value, facet.count });
        }
    }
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
