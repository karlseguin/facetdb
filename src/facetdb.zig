const std = @import("std");

pub const Index = @import("Index.zig"); // only needed while testing

pub const Filter = @import("Filter.zig");
pub const Config = @import("Config.zig");
pub const Database = @import("Database.zig");

pub const IS_DEBUG = @import("builtin").mode == .debug;

pub const Query = Filter.Query;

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
}
