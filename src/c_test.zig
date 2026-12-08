// Tests of the C API through include/facetdb.h as C sees it (translated by
// the build), so that the header and c.zig can't drift apart.
const std = @import("std");
const h = @import("facetdb_h");

const testing = std.testing;

comptime {
    // the exports, which the header's declarations link to
    _ = @import("c.zig");
}

fn str(s: []const u8) h.facetdb_string {
    return .{ .len = @intCast(s.len), .ptr = s.ptr };
}

// "UnknownSortField" -> "UNKNOWN_SORT_FIELD": a word starts at an uppercase
// letter that follows a lowercase one, or that a lowercase one follows (so
// "NotADatabase" is NOT_A_DATABASE and "StorageIO" is STORAGE_IO).
fn macroName(buf: []u8, name: []const u8) []const u8 {
    var n: usize = 0;
    for (name, 0..) |ch, i| {
        const upper = std.ascii.isUpper(ch);
        if (i > 0 and upper and (std.ascii.isLower(name[i - 1]) or (i + 1 < name.len and std.ascii.isLower(name[i + 1])))) {
            buf[n] = '_';
            n += 1;
        }
        buf[n] = std.ascii.toUpper(ch);
        n += 1;
    }
    return buf[0..n];
}

test "c: every error code has its constant, with the code's name" {
    var count: usize = 0;
    @setEvalBranchQuota(100_000);
    inline for (comptime std.meta.declarations(h)) |decl| {
        const value: ?[]const u8 = comptime if (std.mem.eql(u8, decl, "FACETDB_OK"))
            "OK"
        else if (std.mem.startsWith(u8, decl, "FACETDB_ERR_"))
            decl["FACETDB_ERR_".len..]
        else
            null;
        if (value) |expected| {
            const name = std.mem.span(h.facetdb_error_name(@field(h, decl)));
            var buf: [64]u8 = undefined;
            const macro = if (std.mem.eql(u8, name, "OK")) "OK" else macroName(&buf, name);
            try testing.expectEqualStrings(expected, macro);
            count += 1;
        }
    }
    // codes are 0..count-1: the next one doesn't exist
    try testing.expectEqualStrings("Unknown", std.mem.span(h.facetdb_error_name(@intCast(count))));
    try testing.expectEqualStrings("Unknown", std.mem.span(h.facetdb_error_name(-1)));
}

test "c: open with a path that isn't null-terminated, and error codes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The path is followed by junk that must not be read.
    const buf = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/dbXYZ", .{tmp.sub_path});
    defer testing.allocator.free(buf);
    const path = buf[0 .. buf.len - 3];

    const sort_fields = [_]h.facetdb_string{str("price")};
    var config = std.mem.zeroes(h.facetdb_config);
    config.db_path = str(path);
    config.sort_fields = &sort_fields;
    config.sort_fields_len = sort_fields.len;

    var db: ?*h.facetdb_database = null;
    try testing.expectEqual(h.FACETDB_OK, h.facetdb_open(&config, &db));
    defer h.facetdb_close(db);

    const facets = [_]h.facetdb_facet{.{ .name = str("price"), .value = str("cheap") }};
    try testing.expectEqual(h.FACETDB_ERR_INVALID_SORT_VALUE, h.facetdb_insert(db, 1, &facets, facets.len, null));

    var query = std.mem.zeroes(h.facetdb_query);
    query.limit = 10;
    query.sort_field = str("nope");
    var result = std.mem.zeroes(h.facetdb_result);
    try testing.expectEqual(h.FACETDB_ERR_UNKNOWN_SORT_FIELD, h.facetdb_query_run(db, &query, &result));

    // the file is at the path without the junk
    try tmp.dir.access(testing.io, "db", .{});
}

test "c: a path with a NUL in it" {
    var config = std.mem.zeroes(h.facetdb_config);
    config.db_path = str("a\x00b");
    var db: ?*h.facetdb_database = null;
    try testing.expectEqual(h.FACETDB_ERR_INVALID_ARGUMENT, h.facetdb_open(&config, &db));
}
