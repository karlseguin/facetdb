const std = @import("std");

const paged = @import("paged.zig");
const tuning = @import("tuning.zig");

const Allocator = std.mem.Allocator;

const Sorted = @This();

values: Values = .{},
leaves: []const *const Leaf = &.{},
count: u32 = 0, // Documents that have a value

pub const missing = std.math.nan(f64);
pub const Values = paged.Paged(f64, tuning.value_page_bits, missing);

pub const Leaf = extern struct {
    len: u32,
    docs: [capacity]u32,

    pub const capacity = tuning.leaf_capacity;

    pub fn slice(self: *const Leaf) []const u32 {
        return self.docs[0..self.len];
    }
};

// The new value of a document.
pub const Change = struct {
    doc: u32,
    value: f64, // == missing (NaN) it is removed
};

pub fn isMissing(value: f64) bool {
    return value != value;
}

// Text to a sortable value. `missing` if it isn't a number.
pub fn parse(text: []const u8) f64 {
    const value = std.fmt.parseFloat(f64, text) catch return missing;
    // -0.0 and 0.0 have to be the same value
    return if (value == 0) 0 else value;
}

pub fn get(self: *const Sorted, doc: u32) f64 {
    return self.values.get(doc);
}

// For the last generation only.
pub fn destroy(self: *const Sorted, allocator: Allocator) void {
    self.values.destroy(allocator);
    for (self.leaves) |leaf| {
        allocator.destroy(leaf);
    }
    allocator.free(self.leaves);
}

fn lessThan(a_value: f64, a_doc: u32, b_value: f64, b_doc: u32) bool {
    if (a_value != b_value) {
        return a_value < b_value;
    }
    return a_doc < b_doc;
}

// old with the changes applied. A document can only be in changes once.
pub fn edit(old: *const Sorted, tx: *paged.Tracker, changes: []const Change) !Sorted {
    if (changes.len == 0) {
        return old.*;
    }
    const allocator = tx.allocator;

    var values: Values.Editor = try .init(allocator, old.values);
    defer values.deinit(allocator);

    var removes: usize = 0;
    var inserts: usize = 0;
    for (changes) |change| {
        const was = old.values.get(change.doc);
        if (@as(u64, @bitCast(was)) == @as(u64, @bitCast(change.value))) {
            continue;
        }
        removes += @intFromBool(isMissing(was) == false);
        inserts += @intFromBool(isMissing(change.value) == false);
        (try values.ptr(tx, change.doc)).* = change.value;
    }
    if (removes == 0 and inserts == 0) {
        return old.*;
    }

    var editor: Editor = .{ .tx = tx, .old = old, .values = &values };
    defer editor.deinit();

    // Past a certain point, it's cheaper to sort everything than to move
    // things around within leaves (measured at 10M documents: sorting is
    // ~50ns per document, a removal or insert ~1µs).
    if (removes + inserts >= old.count / 16) {
        try editor.rebuild(old.count - removes + inserts);
    } else {
        try editor.leaves.appendSlice(allocator, old.leaves);
        try editor.owned.appendNTimes(allocator, false, old.leaves.len);

        // Until the first insert, every document in a leaf still has its
        // old value...
        for (changes) |change| {
            const was = old.values.get(change.doc);
            if (isMissing(was) == false and @as(u64, @bitCast(was)) != @as(u64, @bitCast(change.value))) {
                try editor.remove(was, change.doc);
            }
        }
        // ...and from here, since the documents that changed were removed,
        // every document in a leaf has its new value.
        for (changes) |change| {
            const was = old.values.get(change.doc);
            if (isMissing(change.value) == false and @as(u64, @bitCast(was)) != @as(u64, @bitCast(change.value))) {
                try editor.insert(change.value, change.doc);
            }
        }
    }

    const leaves = try editor.leaves.toOwnedSlice(allocator);
    try tx.createdSlice(leaves);
    try tx.droppedSlice(old.leaves);

    return .{
        .leaves = leaves,
        .values = try values.finish(tx),
        .count = @intCast(old.count - removes + inserts),
    };
}

const Editor = struct {
    tx: *paged.Tracker,
    old: *const Sorted,
    values: *const Values.Editor,
    leaves: std.ArrayList(*const Leaf) = .empty,
    // leaves[i] was allocated by this editor, and can be written to
    owned: std.ArrayList(bool) = .empty,

    fn deinit(self: *Editor) void {
        self.leaves.deinit(self.tx.allocator);
        self.owned.deinit(self.tx.allocator);
    }

    const Phase = enum { removing, inserting };

    fn valueOf(self: *const Editor, phase: Phase, doc: u32) f64 {
        return switch (phase) {
            .removing => self.old.values.get(doc),
            .inserting => self.values.get(doc),
        };
    }

    // The leaf that (value, doc) is in, or belongs in: the last one that
    // doesn't start after it.
    fn findLeaf(self: *const Editor, phase: Phase, value: f64, doc: u32) usize {
        var lo: usize = 0;
        var hi: usize = self.leaves.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const first = self.leaves.items[mid].docs[0];
            if (lessThan(value, doc, self.valueOf(phase, first), first)) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return if (lo == 0) 0 else lo - 1;
    }

    // The position of the first entry that isn't less than (value, doc).
    fn findInLeaf(self: *const Editor, phase: Phase, leaf: *const Leaf, value: f64, doc: u32) usize {
        var lo: usize = 0;
        var hi: usize = leaf.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const other = leaf.docs[mid];
            if (lessThan(self.valueOf(phase, other), other, value, doc)) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn create(self: *Editor) !*Leaf {
        const leaf = try self.tx.allocator.create(Leaf);
        try self.tx.created(leaf);
        leaf.len = 0;
        return leaf;
    }

    fn writable(self: *Editor, index: usize) !*Leaf {
        const existing = self.leaves.items[index];
        if (self.owned.items[index]) {
            return @constCast(existing);
        }
        const leaf = try self.create();
        try self.tx.dropped(existing);
        leaf.len = existing.len;
        @memcpy(leaf.docs[0..leaf.len], existing.slice());
        self.leaves.items[index] = leaf;
        self.owned.items[index] = true;
        return leaf;
    }

    fn drop(self: *Editor, index: usize) !void {
        try self.tx.dropped(self.leaves.items[index]);
        _ = self.leaves.orderedRemove(index);
        _ = self.owned.orderedRemove(index);
    }

    fn remove(self: *Editor, value: f64, doc: u32) !void {
        const index = self.findLeaf(.removing, value, doc);
        const pos = self.findInLeaf(.removing, self.leaves.items[index], value, doc);
        std.debug.assert(self.leaves.items[index].docs[pos] == doc);

        const leaf = try self.writable(index);
        std.mem.copyForwards(u32, leaf.docs[pos .. leaf.len - 1], leaf.docs[pos + 1 .. leaf.len]);
        leaf.len -= 1;

        if (leaf.len == 0) {
            return self.drop(index);
        }

        // Keeps a run of removals from leaving a trail of nearly empty leaves.
        if (leaf.len <= Leaf.capacity / 4 and index + 1 < self.leaves.items.len) {
            const after = self.leaves.items[index + 1];
            if (leaf.len + after.len <= Leaf.capacity / 2) {
                @memcpy(leaf.docs[leaf.len..][0..after.len], after.slice());
                leaf.len += after.len;
                try self.drop(index + 1);
            }
        }
    }

    fn insert(self: *Editor, value: f64, doc: u32) !void {
        const allocator = self.tx.allocator;
        if (self.leaves.items.len == 0) {
            try self.leaves.ensureUnusedCapacity(allocator, 1);
            try self.owned.ensureUnusedCapacity(allocator, 1);
            const leaf = try self.create();
            leaf.docs[0] = doc;
            leaf.len = 1;
            self.leaves.appendAssumeCapacity(leaf);
            self.owned.appendAssumeCapacity(true);
            return;
        }

        var index = self.findLeaf(.inserting, value, doc);
        var leaf = try self.writable(index);

        if (leaf.len == Leaf.capacity) {
            try self.leaves.ensureUnusedCapacity(allocator, 1);
            try self.owned.ensureUnusedCapacity(allocator, 1);
            const right = try self.create();
            const half = leaf.len / 2;
            right.len = leaf.len - half;
            @memcpy(right.docs[0..right.len], leaf.docs[half..leaf.len]);
            leaf.len = half;
            self.leaves.insertAssumeCapacity(index + 1, right);
            self.owned.insertAssumeCapacity(index + 1, true);

            const first = right.docs[0];
            if (lessThan(value, doc, self.valueOf(.inserting, first), first) == false) {
                index += 1;
                leaf = right;
            }
        }

        const pos = self.findInLeaf(.inserting, leaf, value, doc);
        std.mem.copyBackwards(u32, leaf.docs[pos + 1 .. leaf.len + 1], leaf.docs[pos..leaf.len]);
        leaf.docs[pos] = doc;
        leaf.len += 1;
    }

    // New leaves for every document that has a value.
    fn rebuild(self: *Editor, count: usize) !void {
        const allocator = self.tx.allocator;

        for (self.old.leaves) |leaf| {
            try self.tx.dropped(leaf);
        }

        const Entry = struct {
            doc: u32,
            value: f64,
        };
        const entries = try allocator.alloc(Entry, count);
        defer allocator.free(entries);

        var n: usize = 0;
        for (self.values.pages.items, 0..) |maybe_page, p| {
            const page = maybe_page orelse continue;
            for (page, 0..) |value, i| {
                if (isMissing(value) == false) {
                    entries[n] = .{ .value = value, .doc = @intCast(p * Values.page_len + i) };
                    n += 1;
                }
            }
        }
        std.debug.assert(n == count);

        std.mem.sortUnstable(Entry, entries, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return lessThan(a.value, a.doc, b.value, b.doc);
            }
        }.lt);

        // leaves room for inserts
        const fill: usize = @max(1, Leaf.capacity * 3 / 4);
        const leaf_count = (count + fill - 1) / fill;
        try self.leaves.ensureTotalCapacity(allocator, leaf_count);
        try self.owned.ensureTotalCapacity(allocator, leaf_count);

        var rest: []const Entry = entries;
        while (rest.len != 0) {
            const take = @min(fill, rest.len);
            const leaf = try self.create();
            for (rest[0..take], leaf.docs[0..take]) |entry, *doc| {
                doc.* = entry.doc;
            }
            leaf.len = @intCast(take);
            self.leaves.appendAssumeCapacity(leaf);
            self.owned.appendAssumeCapacity(true);
            rest = rest[take..];
        }
    }
};
