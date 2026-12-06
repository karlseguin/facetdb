const std = @import("std");

pub const Set = @import("Set.zig").Set;
// only for the benchmark's memory accounting
pub const roaring = @import("roaring_c");
pub const Query = @import("Query.zig");
pub const Config = @import("Config.zig");
pub const Sync = @import("Sqlite.zig").Sync;
pub const Database = @import("Database.zig");
pub const Snapshot = @import("Snapshot.zig");
pub const Transition = @import("Transition.zig");
pub const text = @import("text.zig");

pub const String = extern struct {
    len: u32,
    ptr: [*c]const u8,
};

pub const Facet = extern struct {
    name: String,
    value: String,
};

// How documents are identified. Fixed when the database is created.
pub const IdMode = enum(u8) {
    // The caller's u32 is the document id.
    raw = 0,
    // The caller's id is an opaque key (1..max_key_len bytes), mapped to a
    // dense internal id
    mapped = 1,
};

pub const max_key_len = 512;

pub const Facets = extern struct {
    len: u32,
    ptr: [*]const Facet,
};

test {
    _ = @import("testing.zig");
    _ = @import("Set.zig");
    _ = @import("text.zig");
    _ = @import("tests.zig");
}
