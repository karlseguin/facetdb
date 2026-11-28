const std = @import("std");
const fdb = @import("facetdb");

const Index = @import("Index.zig");
const Set = Index.Set;

const Allocator = std.mem.Allocator;

pub const Query = struct {
    diag: Diagnostic = .{},
    clauses: []const Clause = &.{},

    pub const Clause = struct {
        name: []const u8,
        values: []const []const u8,
    };

    pub const Diagnostic = struct {
        ok: bool = true,
        index_len: usize = 0,
    };
};

// Clauses are AND'd, values within a clause are OR'd
//   {cat: [toys]}, {age: [3, 4, 5]} => cat:toys & (age:3 | age:4 | age:5)
//
// null means nothing matches. Otherwise the caller must release the set. It
// can be one of the published sets, so it must never be modified.
pub fn evaluate(allocator: Allocator, lookup: *Index.Lookup, clauses: []const Query.Clause) !?*Set {
    if (clauses.len == 0) {
        return error.EmptyQuery;
    }

    const sets = try allocator.alloc(*Set, clauses.len);
    defer allocator.free(sets);

    var len: usize = 0;
    defer for (sets[0..len]) |set| {
        set.deinit(allocator);
    };

    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(allocator);

    for (clauses) |clause| {
        // a clause that matches nothing means the whole filter matches nothing
        sets[len] = try evaluateClause(allocator, lookup, &key, clause) orelse return null;
        len += 1;
    }

    // smallest first: the result can only shrink
    std.mem.sortUnstable(*Set, sets, {}, struct {
        fn lessThan(_: void, a: *Set, b: *Set) bool {
            return a.count() < b.count();
        }
    }.lessThan);

    if (len == 1) {
        // cancels out the deferred release above
        sets[0].acquire();
        return sets[0];
    }

    const result = try sets[0].intersect(allocator, sets[1]);
    for (sets[2..]) |set| {
        if (result.isEmpty()) {
            break;
        }
        result.intersectInPlace(set);
    }

    if (result.isEmpty()) {
        result.deinit(allocator);
        return null;
    }
    return result;
}

// The clause's values OR'd. null when none of its values exist. Like evaluate,
// the result can be a published set. key is scratch space.
fn evaluateClause(allocator: Allocator, lookup: *Index.Lookup, key: *std.ArrayList(u8), clause: Query.Clause) !?*Set {
    var found: std.ArrayList(*Set) = .empty;
    defer {
        for (found.items) |set| {
            set.deinit(allocator);
        }
        found.deinit(allocator);
    }

    try found.ensureTotalCapacity(allocator, clause.values.len);

    key.clearRetainingCapacity();
    const prefix_len = clause.name.len + 1;
    try key.ensureTotalCapacity(allocator, prefix_len + 1);
    key.appendSliceAssumeCapacity(clause.name);
    key.appendAssumeCapacity(0);

    for (clause.values) |value| {
        key.shrinkRetainingCapacity(prefix_len);
        try key.appendSlice(allocator, value);
        const set = lookup.get(key.items) orelse continue;
        found.appendAssumeCapacity(set);
    }

    return switch (found.items.len) {
        0 => null,
        1 => found.pop().?,
        else => try Set.unionAll(allocator, found.items),
    };
}
