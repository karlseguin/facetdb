// Sizes of the pieces a snapshot is made of. `-Dtiny` (the default for one of
// the two `zig build test` binaries) shrinks everything so that small test
// data still splits pages, leaves, shards and chunks.
const options = @import("build_options");

pub const tiny: bool = options.tiny;

// A set with at most this many documents is a sorted array rather than a
// roaring bitmap.
pub const small_set_max: u32 = if (tiny) 4 else 64;

// Slots (set + children) per page of the slot table.
pub const slot_page_bits = if (tiny) 2 else 10;

// Documents per forward index chunk, and chunk pointers per page.
pub const forward_chunk_bits = if (tiny) 2 else 8;
pub const forward_page_bits = if (tiny) 2 else 10;

// Sort values per page (indexed by document id).
pub const value_page_bits = if (tiny) 2 else 10;

// Document keys per page (mapped id mode, indexed by document id).
pub const key_page_bits = if (tiny) 2 else 10;

// Document ids per leaf of a sorted index. 1023 makes a leaf 4KB.
pub const leaf_capacity = if (tiny) 6 else 1023;

// The name => id map doubles its shard count when the average shard holds
// more than this.
pub const shard_target: u32 = if (tiny) 4 else 512;

// Config.payload_cache_size's default. Tiny holds a few small payloads, so
// that tests evict (and skip the big ones).
pub const payload_cache_size: usize = if (tiny) 2048 else 64 * 1024 * 1024;

// Startup loads this many documents per generation, to bound the memory the
// builder needs.
pub const load_batch: u32 = if (tiny) 7 else 1 << 20;
