const std = @import("std");

pub const Set = @import("Set.zig").Set;
// only for the benchmark's memory accounting
pub const roaring = @import("roaring_c");
pub const Query = @import("Query.zig");
pub const Config = @import("Config.zig");
pub const Database = @import("Database.zig");
pub const Snapshot = @import("Snapshot.zig");
pub const Transition = @import("Transition.zig");

pub const IS_DEBUG = @import("builtin").mode == .debug;

const Allocator = std.mem.Allocator;

pub const String = extern struct {
    len: u32,
    ptr: [*c]const u8,
};

pub const Facet = extern struct {
    name: String,
    value: String,
};

pub const Facets = extern struct {
    len: u32,
    ptr: [*]const Facet,
};

test {
    _ = @import("testing.zig");
    _ = @import("Set.zig");
    _ = @import("tests.zig");
}
