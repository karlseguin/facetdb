const std = @import("std");

pub const Index = @import("Index.zig"); // only needed while testing

pub const Query = @import("Query.zig");
pub const Config = @import("Config.zig");
pub const Database = @import("Database.zig");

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
