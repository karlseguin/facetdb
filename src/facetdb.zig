const std = @import("std");

pub const Index = @import("Index.zig"); // only needed while testing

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

    pub fn key(self: Facet, allocator: Allocator) ![]u8 {
        const name = self.name;
        const value = self.value;
        const buf = try allocator.alloc(u8, name.len + value.len + 1);

        @memcpy(buf[0..name.len], name.ptr[0..name.len]);
        buf[name.len] = 0;
        @memcpy(buf[name.len + 1 ..], value.ptr[0..value.len]);
        return buf;
    }
};

pub const Facets = extern struct {
    len: u32,
    ptr: [*]const Facet,
};

test {
    _ = Index;
}
