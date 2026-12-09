const std = @import("std");

// std.mem.order for bytes, which compares one byte at a time. Names are
// sorted at startup (every set is new then), where that was most of the
// sorts' cost. Big-endian words compare like their bytes.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        const x = std.mem.readInt(u64, a[i..][0..8], .big);
        const y = std.mem.readInt(u64, b[i..][0..8], .big);
        if (x != y) {
            return std.math.order(x, y);
        }
    }
    // text trigram keys are 4 bytes
    if (i + 4 <= n) {
        const x = std.mem.readInt(u32, a[i..][0..4], .big);
        const y = std.mem.readInt(u32, b[i..][0..4], .big);
        if (x != y) {
            return std.math.order(x, y);
        }
        i += 4;
    }
    while (i < n) : (i += 1) {
        if (a[i] != b[i]) {
            return std.math.order(a[i], b[i]);
        }
    }
    return std.math.order(a.len, b.len);
}

pub fn lessThan(a: []const u8, b: []const u8) bool {
    return order(a, b) == .lt;
}

test order {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    for (0..20_000) |_| {
        const a_len = random.uintAtMost(usize, a.len);
        const b_len = random.uintAtMost(usize, b.len);
        // A small alphabet, and b mostly a copy of a, so that they often
        // share a prefix and differ anywhere in a word.
        for (a[0..a_len]) |*c| c.* = random.uintAtMost(u8, 2) *% 127;
        @memcpy(b[0..@min(a_len, b_len)], a[0..@min(a_len, b_len)]);
        for (b[0..b_len], 0..) |*c, i| {
            if (i >= a_len or random.uintLessThan(u8, 8) == 0) {
                c.* = random.uintAtMost(u8, 2) *% 127;
            }
        }
        try std.testing.expectEqual(std.mem.order(u8, a[0..a_len], b[0..b_len]), order(a[0..a_len], b[0..b_len]));
    }
}
