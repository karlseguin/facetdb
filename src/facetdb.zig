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

// What a document's payload is: bytes stored with it and returned by queries
// (Query.results = .payloads).
pub const PayloadMode = enum(u8) {
    // Anything
    bytes = 0,
    // JSON, which the caller guarantees: it's not checked. Queries can
    // return payloads as JSON (Query.format = .json).
    json = 1,
    // JSON, checked when it's queued (error.InvalidJson). Only what's
    // written in this mode: the mode isn't stored, so a payload written
    // before, in another one, is returned as it is.
    json_checked = 2,

    pub fn isJson(self: PayloadMode) bool {
        return self != .bytes;
    }
};

pub const max_payload_len = 16 * 1024 * 1024;

// The most bytes of payloads in a result, and the longest Result.json
// (error.ResultTooLarge). Not 4GB: bindings often measure bytes with a C int
// (Go's C.GoBytes does).
pub const max_result_len = std.math.maxInt(i32);

// Config.payload_cache_size's default (FACETDB_DEFAULT_PAYLOAD_CACHE_SIZE). A
// test build makes it tiny: see tuning.
pub const default_payload_cache_size: usize = @import("tuning.zig").payload_cache_size;

pub const Facets = extern struct {
    len: u32,
    ptr: [*]const Facet,
};

test {
    _ = @import("testing.zig");
    _ = @import("bytes.zig");
    _ = @import("Set.zig");
    _ = @import("text.zig");
    _ = @import("json.zig");
    _ = @import("tests.zig");
}
