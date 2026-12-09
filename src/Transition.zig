// Builds the next generation from the current one and a set of document
// changes. Only one can exist at a time.
//
//   var transition = try Transition.init(allocator, schema, state, current);
//   defer transition.deinit();
//   try transition.change(id, was, now);    // for every changed document
//   try transition.finish();                // builds the next Snapshot
//   ... anything that can still fail (committing to storage) ...
//   const next = transition.commit();       // can't fail
//
// Until commit, nothing the current generation references is touched.
const std = @import("std");

const bytes = @import("bytes.zig");
const paged = @import("paged.zig");
const text = @import("text.zig");
const tuning = @import("tuning.zig");
const Snapshot = @import("Snapshot.zig");
const Sorted = @import("Sorted.zig");
const Set = @import("Set.zig").Set;

const Allocator = std.mem.Allocator;
const Schema = Snapshot.Schema;
const NameMap = Snapshot.NameMap;
const Forward = Snapshot.Forward;
const Children = Snapshot.Children;

const none = Snapshot.none;

const Transition = @This();

allocator: Allocator,
// the delta keys
arena: std.heap.ArenaAllocator,
schema: *const Schema,
state: *State,
old: *const Snapshot,

// the documents to add to and remove from each set that changes, in the order
// they were first seen: an index here is stable (refs and short hold them)
deltas: std.ArrayList(Delta) = .empty,
// The deltas' indexes, found by set name (KeyAdapter). Just the index: it's
// 4 bytes an entry, and growing rehashes with the hashes in deltas.
delta_index: std.HashMapUnmanaged(u32, void, IndexContext, std.hash_map.default_max_load_percentage) = .empty,
// 4 byte names (text trigrams, see text.zig) => their index in deltas. They're
// most of the lookups, and a u32 is much cheaper to hash and compare.
short: std.HashMapUnmanaged(u32, u32, ShortContext, std.hash_map.default_max_load_percentage) = .empty,
// documents whose sets changed, and what they're now in (slices of refs)
docs: std.ArrayList(DocChange) = .empty,
refs: std.ArrayList(u32) = .empty,
all_adds: std.ArrayList(u32) = .empty,
all_removes: std.ArrayList(u32) = .empty,
// one list per sort field
sorts: []std.ArrayList(Sorted.Change),

tx: paged.Tracker,
next: ?*Snapshot = null,
committed: bool = false,
slot_len: u32,
// how many ids we used from the end of state.free
taken: usize = 0,
// slot ids that become free once this is committed
freed: std.ArrayList(u32) = .empty,

// Mapped id mode: documents whose key is set or removed, and the doc ids that
// come with that.
key_changes: std.ArrayList(KeyChange) = .empty,
doc_len: u32,
// how many ids we used from the end of state.doc_free
doc_taken: usize = 0,
// doc ids that become free once this is committed
doc_freed: std.ArrayList(u32) = .empty,

// documents whose analyzed text changed (Config.text_fields)
text_changes: std.ArrayList(TextChange) = .empty,

// What outlives a single transition.
pub const State = struct {
    pool: Snapshot.Pool,
    // Slot ids below the current generation's slot_len that aren't used
    free: std.ArrayList(u32) = .empty,
    // Doc ids below the current generation's doc_len without a key (mapped
    // id mode), lowest last so that it's reused first.
    doc_free: std.ArrayList(u32) = .empty,

    pub fn init(allocator: Allocator) State {
        return .{ .pool = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *State) void {
        self.free.deinit(self.pool.allocator);
        self.doc_free.deinit(self.pool.allocator);
        self.pool.deinit();
    }
};

// A document as the indexes see it.
pub const Doc = struct {
    // The name of every set it's in, with every ancestor of a hierarchical
    // value included. When a change has both a was and a now, they're diffed,
    // so both must be sorted and without duplicates. A document that's only
    // added or removed can have them in any order, duplicates included.
    keys: []const []const u8,
    // One per sort field, Sorted.missing when it doesn't have one.
    values: []const f64,
    // Its analyzed text (see text.zig), empty if it has none.
    text: []const u8 = "",
};

const Delta = struct {
    // the set's name, ours (in arena)
    key: []const u8,
    hash: u64,
    adds: std.ArrayList(u32) = .empty,
    removes: std.ArrayList(u32) = .empty,
    // How many added documents (addAll) are in this set: they're put in adds
    // by finish, in id order.
    deferred: u32 = 0,
    // The last document addAll counted, to skip a duplicate key
    last: u32 = none,
    // The set's slot in the next generation, known once finish has built it
    id: u32 = none,
    // The set's slot in the current generation, none if it doesn't exist.
    // Looked up once per set rather than once per document.
    old: u32 = none,
    // isolated sets aren't in the forward index
    isolated: bool = false,
};

// A document's key.
const KeyChange = struct {
    id: u32,
    // null removes it
    key: ?[]const u8,
};

// A document's text, already what the next generation keeps (ours until
// commit, see tx): at startup every document has one, and a copy of each to
// make them from later was 8MB of a 62K document load's peak.
const TextChange = struct {
    id: u32,
    // null removes it
    text: ?*const Snapshot.DocKey,
};

// refs[start..][0..len] is the document's forward entry. An added document's
// (addAll) is followed by its isolated sets: refs[start..][0..adds] are the
// sets finish adds it to.
const DocChange = struct {
    id: u32,
    start: u32,
    len: u32,
    adds: u32 = 0,

    fn lessThan(_: void, a: DocChange, b: DocChange) bool {
        return a.id < b.id;
    }
};

// A ref is a slot id or, with this bit set, the index of the delta of a set
// that doesn't have a slot id yet.
const pending_ref: u32 = 1 << 31;

pub fn init(allocator: Allocator, schema: *const Schema, state: *State, old: *const Snapshot) !Transition {
    const sorts = try allocator.alloc(std.ArrayList(Sorted.Change), schema.sort_fields.len);
    @memset(sorts, .empty);
    return .{
        .old = old,
        .state = state,
        .sorts = sorts,
        .schema = schema,
        .allocator = allocator,
        .arena = .init(allocator),
        .tx = .{ .allocator = allocator },
        .slot_len = old.slot_len,
        .doc_len = old.doc_len,
    };
}

pub fn deinit(self: *Transition) void {
    const allocator = self.allocator;
    if (self.next) |header| {
        self.state.pool.put(header);
    }
    if (self.committed == false) {
        self.tx.abort();
    }
    for (self.deltas.items) |*d| {
        d.adds.deinit(allocator);
        d.removes.deinit(allocator);
    }
    self.deltas.deinit(allocator);
    self.delta_index.deinit(allocator);
    self.short.deinit(allocator);
    self.docs.deinit(allocator);
    self.refs.deinit(allocator);
    self.all_adds.deinit(allocator);
    self.all_removes.deinit(allocator);
    for (self.sorts) |*list| {
        list.deinit(allocator);
    }
    allocator.free(self.sorts);
    self.freed.deinit(allocator);
    self.key_changes.deinit(allocator);
    self.doc_freed.deinit(allocator);
    self.text_changes.deinit(allocator);
    self.arena.deinit();
}

pub fn isEmpty(self: *const Transition) bool {
    if (self.deltas.items.len != 0 or self.all_adds.items.len != 0 or self.all_removes.items.len != 0 or self.key_changes.items.len != 0 or self.text_changes.items.len != 0) {
        return false;
    }
    for (self.sorts) |list| {
        if (list.items.len != 0) {
            return false;
        }
    }
    return true;
}

// was is the document in the current generation (null if it isn't there),
// now is what it becomes (null to delete it). Each document can only be
// changed once per transition.
pub fn change(self: *Transition, id: u32, was: ?Doc, now: ?Doc) !void {
    const allocator = self.allocator;
    if (was != null and now != null) {
        try self.diff(id, was.?.keys, now.?.keys);
    } else if (now) |d| {
        try self.addAll(id, d.keys);
    } else if (was) |d| {
        try self.removeAll(id, d.keys);
    }

    if (was == null and now != null) {
        try self.all_adds.append(allocator, id);
    } else if (was != null and now == null) {
        try self.all_removes.append(allocator, id);
    }

    const old_text: []const u8 = if (was) |d| d.text else "";
    const new_text: []const u8 = if (now) |d| d.text else "";
    if (std.mem.eql(u8, old_text, new_text) == false) {
        try self.text_changes.ensureUnusedCapacity(allocator, 1);
        var doc_text: ?*const Snapshot.DocKey = null;
        if (new_text.len != 0) {
            const created = try Snapshot.DocKey.create(allocator, new_text);
            try self.tx.created(created);
            doc_text = created;
        }
        self.text_changes.appendAssumeCapacity(.{ .id = id, .text = doc_text });
    }

    for (self.sorts, 0..) |*list, field| {
        const old_value = if (was) |d| d.values[field] else Sorted.missing;
        const new_value = if (now) |d| d.values[field] else Sorted.missing;
        if (@as(u64, @bitCast(old_value)) != @as(u64, @bitCast(new_value))) {
            try list.append(allocator, .{ .doc = id, .value = new_value });
        }
    }
}

// A new document: it's added to every set, in whatever order its keys are.
// It's only counted here: finish puts it in the sets' adds, going through the
// documents in id order, so the adds are sorted whatever order documents came
// in (at startup, mapped ids come in key order) and sized exactly. Its refs
// are all pending (delta indexes), which is what finish needs, and which
// buildForward resolves either way.
fn addAll(self: *Transition, id: u32, keys: []const []const u8) !void {
    if (keys.len == 0) {
        return;
    }
    const allocator = self.allocator;
    try self.refs.ensureUnusedCapacity(allocator, keys.len);
    try self.docs.ensureUnusedCapacity(allocator, 1);
    const start = self.refs.items.len;
    // The forward entry from the front of what's reserved, the isolated sets
    // from the back, moved next to it after.
    const reserved = self.refs.unusedCapacitySlice()[0..keys.len];
    var forward: usize = 0;
    var isolated: usize = 0;
    for (keys) |key| {
        const index = try self.delta(key);
        const d = &self.deltas.items[index];
        if (d.last == id) {
            continue;
        }
        d.last = id;
        d.deferred += 1;
        // The forward index is only for counting, which isolated sets are
        // never part of.
        if (d.isolated) {
            isolated += 1;
            reserved[keys.len - isolated] = pending_ref | index;
        } else {
            reserved[forward] = pending_ref | index;
            forward += 1;
        }
    }
    @memmove(reserved[forward..][0..isolated], reserved[keys.len - isolated ..]);
    self.refs.items.len += forward + isolated;
    self.docs.appendAssumeCapacity(.{
        .id = id,
        .start = @intCast(start),
        .len = @intCast(forward),
        .adds = @intCast(forward + isolated),
    });
}

// A removed document: like addAll, but it leaves every set, and its forward
// entry is emptied.
fn removeAll(self: *Transition, id: u32, keys: []const []const u8) !void {
    if (keys.len == 0) {
        return;
    }
    const allocator = self.allocator;
    try self.docs.ensureUnusedCapacity(allocator, 1);
    for (keys) |key| {
        const index = try self.delta(key);
        const d = &self.deltas.items[index];
        if (endsWith(d.removes.items, id) == false) {
            try d.removes.append(allocator, id);
        }
    }
    self.docs.appendAssumeCapacity(.{ .id = id, .start = @intCast(self.refs.items.len), .len = 0 });
}

fn endsWith(ids: []const u32, id: u32) bool {
    return ids.len != 0 and ids[ids.len - 1] == id;
}

// A document that changes: its sorted keys are merged to find the sets it
// joins and leaves.
fn diff(self: *Transition, id: u32, old_keys: []const []const u8, new_keys: []const []const u8) !void {
    const allocator = self.allocator;
    var changed = false;
    var i: usize = 0;
    var j: usize = 0;
    while (i < old_keys.len or j < new_keys.len) {
        const order: std.math.Order = if (i == old_keys.len)
            .gt
        else if (j == new_keys.len)
            .lt
        else
            bytes.order(old_keys[i], new_keys[j]);

        switch (order) {
            .eq => {
                i += 1;
                j += 1;
            },
            .lt => {
                const index = try self.delta(old_keys[i]);
                try self.deltas.items[index].removes.append(allocator, id);
                changed = true;
                i += 1;
            },
            .gt => {
                const index = try self.delta(new_keys[j]);
                try self.deltas.items[index].adds.append(allocator, id);
                changed = true;
                j += 1;
            },
        }
    }

    if (changed) {
        // The forward index is only for counting, which isolated sets are
        // never part of.
        try self.refs.ensureUnusedCapacity(allocator, new_keys.len);
        try self.docs.ensureUnusedCapacity(allocator, 1);
        const start = self.refs.items.len;
        for (new_keys) |key| {
            if (self.schema.isIsolatedKey(key)) {
                continue;
            }
            // A set that exists and that this document is in keeps its slot.
            // One that doesn't exist has a delta: we just added to it.
            const ref = self.old.find(key) orelse (pending_ref | @as(u32, @intCast(self.findDelta(key).?)));
            self.refs.appendAssumeCapacity(ref);
        }
        self.docs.appendAssumeCapacity(.{
            .id = id,
            .start = @intCast(start),
            .len = @intCast(self.refs.items.len - start),
        });
    }
}

// Mapped id mode: an unused doc id for a new document. Ids freed by this
// transition aren't reused by it (a document can only change once).
pub fn allocDoc(self: *Transition) u32 {
    const free = self.state.doc_free.items;
    if (self.doc_taken < free.len) {
        self.doc_taken += 1;
        return free[free.len - self.doc_taken];
    }
    const id = self.doc_len;
    self.doc_len += 1;
    return id;
}

// Mapped id mode: gives a document its key, or removes it (and frees its id)
// when key is null. Each document's key can only be changed once per
// transition.
pub fn setKey(self: *Transition, id: u32, key: ?[]const u8) !void {
    const allocator = self.allocator;
    const owned = if (key) |k| try self.arena.allocator().dupe(u8, k) else null;
    try self.key_changes.append(allocator, .{ .id = id, .key = owned });
    if (key == null) {
        errdefer _ = self.key_changes.pop();
        try self.doc_freed.append(allocator, id);
    } else if (id >= self.doc_len) {
        // loading, ids come from storage
        self.doc_len = id + 1;
    }
}

// The index of key's delta, created if it doesn't exist.
fn delta(self: *Transition, key: []const u8) !u32 {
    if (key.len != 4) {
        return self.deltaIndex(key);
    }
    const gop = try self.short.getOrPut(self.allocator, std.mem.readInt(u32, key[0..4], .little));
    if (gop.found_existing == false) {
        errdefer self.short.removeByPtr(gop.key_ptr);
        gop.value_ptr.* = try self.deltaIndex(key);
    }
    return gop.value_ptr.*;
}

const ShortContext = struct {
    pub fn hash(_: ShortContext, key: u32) u64 {
        // The hash map uses the low bits for the bucket and the high ones for
        // the fingerprint, and every bit of a key matters: a trigram's first
        // byte is always 0.
        const h: u64 = @as(u64, key) *% 0x9E3779B97F4A7C15;
        return h ^ (h >> 32);
    }

    pub fn eql(_: ShortContext, a: u32, b: u32) bool {
        return a == b;
    }
};

fn deltaIndex(self: *Transition, key: []const u8) !u32 {
    const allocator = self.allocator;
    try self.deltas.ensureUnusedCapacity(allocator, 1);
    const hash = std.hash.Wyhash.hash(0, key);
    const ctx: IndexContext = .{ .deltas = self.deltas.items };
    const gop = try self.delta_index.getOrPutContextAdapted(allocator, key, KeyAdapter{ .deltas = self.deltas.items, .key_hash = hash }, ctx);
    if (gop.found_existing) {
        return gop.key_ptr.*;
    }
    errdefer self.delta_index.removeByPtr(gop.key_ptr);
    const owned = try self.arena.allocator().dupe(u8, key);
    const index: u32 = @intCast(self.deltas.items.len);
    gop.key_ptr.* = index;
    self.deltas.appendAssumeCapacity(.{
        .key = owned,
        .hash = hash,
        .old = self.old.find(key) orelse none,
        .isolated = self.schema.isIsolatedKey(key),
    });
    return index;
}

fn findDelta(self: *const Transition, key: []const u8) ?u32 {
    const adapter: KeyAdapter = .{ .deltas = self.deltas.items, .key_hash = std.hash.Wyhash.hash(0, key) };
    return self.delta_index.getKeyAdapted(key, adapter);
}

const IndexContext = struct {
    deltas: []const Delta,

    pub fn hash(self: IndexContext, index: u32) u64 {
        return self.deltas[index].hash;
    }

    pub fn eql(_: IndexContext, a: u32, b: u32) bool {
        return a == b;
    }
};

// Finds a delta's index by its set's name. The hash is the name's, computed
// once by the caller.
const KeyAdapter = struct {
    deltas: []const Delta,
    key_hash: u64,

    pub fn hash(self: KeyAdapter, _: []const u8) u64 {
        return self.key_hash;
    }

    pub fn eql(self: KeyAdapter, key: []const u8, index: u32) bool {
        return std.mem.eql(u8, key, self.deltas[index].key);
    }
};

// Puts the added documents (see addAll) in their sets' adds, in id order.
// The docs are sorted here, buildForward needs them that way too.
fn fillAdds(self: *Transition) !void {
    const allocator = self.allocator;
    const docs = self.docs.items;
    if (std.sort.isSorted(DocChange, docs, {}, DocChange.lessThan) == false) {
        std.mem.sortUnstable(DocChange, docs, {}, DocChange.lessThan);
    }

    const deltas = self.deltas.items;
    for (deltas) |*d| {
        // Precise: most sets are small, and a list's first growth would round
        // them up to 16 ids.
        if (d.deferred != 0) {
            try d.adds.ensureTotalCapacityPrecise(allocator, d.adds.items.len + d.deferred);
        }
    }
    const refs = self.refs.items;
    for (docs) |doc| {
        for (refs[doc.start..][0..doc.adds]) |ref| {
            deltas[ref & ~pending_ref].adds.appendAssumeCapacity(doc.id);
        }
    }
}

const Structural = struct {
    parent: []const u8,
    key: []const u8,
    id: u32,
    added: bool,
};

const NameChange = struct {
    hash: u32,
    id: u32,
    added: bool,
};

// Builds the next generation. On error, the transition can only be deinit'd.
pub fn finish(self: *Transition) !void {
    std.debug.assert(self.next == null);
    const allocator = self.allocator;
    const old = self.old;
    const tx = &self.tx;

    var slots: Snapshot.Slots.Editor = try .init(allocator, old.slots);
    defer slots.deinit(allocator);

    var names: std.ArrayList(NameChange) = .empty;
    defer names.deinit(allocator);

    // sets that are added or removed
    var structural: std.ArrayList(Structural) = .empty;
    defer structural.deinit(allocator);

    const Created = struct {
        key: []const u8,
        set: *const Set,
        delta: *Delta,
    };
    var created: std.ArrayList(Created) = .empty;
    defer created.deinit(allocator);

    try self.fillAdds();

    const sep = self.schema.hierarchy_sep;
    for (self.deltas.items) |*d| {
        const key = d.key;
        sortDocs(d.adds.items);
        sortDocs(d.removes.items);

        const old_id: ?u32 = if (d.old == none) null else d.old;
        d.id = d.old;
        if (d.adds.items.len == 0 and d.removes.items.len == 0) {
            continue;
        }

        const old_set: ?*const Set = if (old_id) |id| old.set(id) else null;
        const new_set = try Set.apply(allocator, old_set, key, d.adds.items, d.removes.items);
        // The set has them now. At startup these lists are everything that's
        // indexed: kept until deinit, they'd be there next to the sets, the
        // forward index and the rest of what's still to build.
        d.adds.clearAndFree(allocator);
        d.removes.clearAndFree(allocator);

        if (new_set.count == 0) {
            new_set.destroy(allocator);
            d.id = none;
            const id = old_id orelse continue;
            // its children are removed with the rest of the lists, below
            (try slots.ptr(tx, id)).set = null;
            try tx.dropped(old_set.?);
            try self.freed.append(allocator, id);
            try names.append(allocator, .{ .hash = NameMap.hash(key), .id = id, .added = false });
            try structural.append(allocator, .{ .parent = parentKey(key, sep), .key = key, .id = id, .added = false });
            continue;
        }

        try tx.created(new_set);
        if (old_id) |id| {
            (try slots.ptr(tx, id)).set = new_set;
            try tx.dropped(old_set.?);
        } else {
            try created.append(allocator, .{ .key = key, .set = new_set, .delta = d });
        }
    }

    // New sets get their slots in name order. At startup (when every set is
    // new) this means that a facet's values have consecutive ids, and that
    // going through them in order (which facet counting does) is going
    // through memory in order.
    std.mem.sortUnstable(Created, created.items, {}, struct {
        fn lessThan(_: void, a: Created, b: Created) bool {
            return bytes.lessThan(a.key, b.key);
        }
    }.lessThan);
    for (created.items) |new| {
        const id = self.allocSlot();
        new.delta.id = id;
        (try slots.ptr(tx, id)).* = .{ .set = new.set };
        try names.append(allocator, .{ .hash = NameMap.hash(new.key), .id = id, .added = true });
        try structural.append(allocator, .{ .parent = parentKey(new.key, sep), .key = new.key, .id = id, .added = true });
    }

    try self.buildChildren(&slots, &names, structural.items);
    const new_names = try self.buildNames(names.items);
    const new_forward = try self.buildForward();

    const sorts = try allocator.alloc(Sorted, old.sorts.len);
    try tx.createdSlice(sorts);
    try tx.droppedSlice(old.sorts);
    for (sorts, old.sorts, self.sorts) |*sorted, *old_sorted, changes| {
        sorted.* = try Sorted.edit(old_sorted, tx, changes.items);
    }

    var all = old.all;
    if (self.all_adds.items.len != 0 or self.all_removes.items.len != 0) {
        sortDocs(self.all_adds.items);
        sortDocs(self.all_removes.items);
        const new_all = try Set.apply(allocator, old.all, "", self.all_adds.items, self.all_removes.items);
        try tx.created(new_all);
        try tx.dropped(old.all);
        all = new_all;
    }

    const new_slots = try slots.finish(tx);
    const new_keys = try self.buildKeys();
    const new_texts = try self.buildTexts();

    // so that commit can't fail
    try self.state.free.ensureUnusedCapacity(allocator, self.freed.items.len);
    try self.state.doc_free.ensureUnusedCapacity(allocator, self.doc_freed.items.len);

    const header = try self.state.pool.get();
    header.* = .{
        .pool = &self.state.pool,
        .generation = old.generation + 1,
        .all = all,
        .names = new_names,
        .slots = new_slots,
        .slot_len = self.slot_len,
        .forward = new_forward,
        .sorts = sorts,
        .keys = new_keys,
        .doc_len = self.doc_len,
        .texts = new_texts,
        .labels = old.labels,
    };
    self.next = header;

    // The labels are words of the values of some facets: they only change
    // when one of those facets gains or loses a value.
    var relabel = false;
    for (structural.items) |s| {
        const name_end = std.mem.indexOfScalar(u8, s.key, 0) orelse s.key.len;
        if (self.schema.isLabelFacet(s.key[0..name_end])) {
            relabel = true;
            break;
        }
    }
    if (relabel) {
        const labels = try text.buildLabels(allocator, header, self.schema);
        if (labels) |l| {
            try tx.created(l);
        }
        if (old.labels) |l| {
            try tx.dropped(l);
        }
        header.labels = labels;
    }
}

// The next generation. It isn't referenced by anything yet (ref is 0), the
// caller has to publish it.
pub fn commit(self: *Transition) *Snapshot {
    const next = self.next.?;
    self.next = null;
    self.committed = true;

    const free = &self.state.free;
    free.shrinkRetainingCapacity(free.items.len - self.taken);
    free.appendSliceAssumeCapacity(self.freed.items);

    const doc_free = &self.state.doc_free;
    doc_free.shrinkRetainingCapacity(doc_free.items.len - self.doc_taken);
    doc_free.appendSliceAssumeCapacity(self.doc_freed.items);

    self.tx.fresh.deinit(self.allocator);
    // Nothing reads this until the old generation is reclaimed, which can't
    // happen before the caller publishes next and releases the old one.
    @constCast(self.old).garbage = self.tx.replaced;
    self.tx.replaced = .{};
    return next;
}

fn buildKeys(self: *Transition) !Snapshot.Keys {
    const old = self.old.keys;
    if (self.key_changes.items.len == 0) {
        return old;
    }
    const allocator = self.allocator;
    const tx = &self.tx;

    var keys: Snapshot.Keys.Editor = try .init(allocator, old);
    defer keys.deinit(allocator);

    for (self.key_changes.items) |kc| {
        const ptr = try keys.ptr(tx, kc.id);
        if (ptr.*) |existing| {
            try tx.dropped(existing);
            ptr.* = null;
        }
        if (kc.key) |key| {
            const doc_key = try Snapshot.DocKey.create(allocator, key);
            try tx.created(doc_key);
            ptr.* = doc_key;
        }
    }
    return keys.finish(tx);
}

fn buildTexts(self: *Transition) !Snapshot.Texts {
    const old = self.old.texts;
    if (self.text_changes.items.len == 0) {
        return old;
    }
    const allocator = self.allocator;
    const tx = &self.tx;

    var texts: Snapshot.Texts.Editor = try .init(allocator, old);
    defer texts.deinit(allocator);

    for (self.text_changes.items) |tc| {
        const ptr = try texts.ptr(tx, tc.id);
        if (ptr.*) |existing| {
            try tx.dropped(existing);
            ptr.* = null;
        }
        ptr.* = tc.text;
    }
    return texts.finish(tx);
}

// Ids freed by this transition aren't reused by it: the old slot can still
// have a list of children to remove.
fn allocSlot(self: *Transition) u32 {
    const free = self.state.free.items;
    if (self.taken < free.len) {
        self.taken += 1;
        return free[free.len - self.taken];
    }
    const id = self.slot_len;
    self.slot_len += 1;
    return id;
}

// The slot a set will have in the next generation.
fn nextId(self: *const Transition, key: []const u8) ?u32 {
    if (self.findDelta(key)) |index| {
        const d = &self.deltas.items[index];
        return if (d.id == none) null else d.id;
    }
    return self.old.find(key);
}

// Applies the added and removed sets to their parents' lists of children. A
// facet's slot ("name", the parent of the top-level values) is created with
// its first child, and removed with its last.
fn buildChildren(self: *Transition, slots: *Snapshot.Slots.Editor, names: *std.ArrayList(NameChange), structural: []Structural) !void {
    const allocator = self.allocator;
    const old = self.old;
    const tx = &self.tx;

    std.mem.sortUnstable(Structural, structural, {}, struct {
        fn lessThan(_: void, a: Structural, b: Structural) bool {
            return switch (bytes.order(a.parent, b.parent)) {
                .lt => true,
                .gt => false,
                .eq => bytes.lessThan(a.key, b.key),
            };
        }
    }.lessThan);

    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(allocator);

    var start: usize = 0;
    while (start < structural.len) {
        const parent = structural[start].parent;
        var end = start + 1;
        while (end < structural.len and std.mem.eql(u8, structural[end].parent, parent)) {
            end += 1;
        }
        const changes = structural[start..end];
        start = end;

        const old_parent = old.find(parent);
        const old_list: ?*const Children = if (old_parent) |id| old.slots.get(id).children else null;
        const old_ids: []const u32 = if (old_list) |list| list.ids() else &.{};

        ids.clearRetainingCapacity();
        try ids.ensureTotalCapacity(allocator, old_ids.len + changes.len);
        var o: usize = 0;
        for (changes) |c| {
            // everything before the change is kept as-is
            const pos = o + childPosition(old, old_ids[o..], c.key);
            ids.appendSliceAssumeCapacity(old_ids[o..pos]);
            o = pos;
            if (o < old_ids.len and std.mem.eql(u8, old.set(old_ids[o]).name(), c.key)) {
                // removed (or replaced)
                o += 1;
            }
            if (c.added) {
                ids.appendAssumeCapacity(c.id);
            }
        }
        ids.appendSliceAssumeCapacity(old_ids[o..]);

        var list: ?*const Children = null;
        if (ids.items.len != 0) {
            const new_list = try Children.create(allocator, ids.items);
            try tx.created(new_list);
            list = new_list;
        }
        if (old_list) |l| {
            try tx.dropped(l);
        }

        const is_facet = std.mem.indexOfScalar(u8, parent, 0) == null;
        if (is_facet == false) {
            if (self.nextId(parent)) |id| {
                (try slots.ptr(tx, id)).children = list;
            } else if (list != null) {
                // a set without its parent: the keys weren't expanded
                return error.InvalidHierarchy;
            } else if (old_parent) |id| {
                (try slots.ptr(tx, id)).children = null;
            }
            continue;
        }

        if (old_parent) |id| {
            const slot = try slots.ptr(tx, id);
            if (list != null) {
                slot.children = list;
                continue;
            }
            try tx.dropped(slot.set.?);
            slot.* = .{};
            try self.freed.append(allocator, id);
            try names.append(allocator, .{ .hash = NameMap.hash(parent), .id = id, .added = false });
        } else if (list != null) {
            const facet = try Set.init(allocator, parent, &.{});
            try tx.created(facet);
            const id = self.allocSlot();
            (try slots.ptr(tx, id)).* = .{ .set = facet, .children = list };
            try names.append(allocator, .{ .hash = NameMap.hash(parent), .id = id, .added = true });
        }
    }
}

// How many of the ids (which are sorted by name) have a name less than key.
// Gallops, then bisects: a list with 100K children might have a single
// change, or most of it might be changing.
fn childPosition(snapshot: *const Snapshot, ids: []const u32, key: []const u8) usize {
    var hi: usize = 1;
    while (hi <= ids.len and bytes.lessThan(snapshot.set(ids[hi - 1]).name(), key)) {
        hi *= 2;
    }
    // ids[hi / 2 - 1] is less than key (or hi is 1), ids[hi - 1] isn't (or
    // is past the end)
    var lo: usize = hi / 2;
    hi = @min(hi - 1, ids.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (bytes.lessThan(snapshot.set(ids[mid]).name(), key)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

fn buildNames(self: *Transition, changes: []NameChange) !NameMap {
    const allocator = self.allocator;
    const tx = &self.tx;
    const old = self.old.names;

    if (changes.len == 0) {
        return old;
    }

    var count: usize = old.count;
    for (changes) |c| {
        if (c.added) count += 1 else count -= 1;
    }

    // never shrinks
    var shard_count: usize = @max(1, old.shards.len);
    while (count > shard_count * tuning.shard_target) {
        shard_count *= 2;
    }
    const grow = shard_count != old.shards.len;
    const mask: u32 = @intCast(shard_count - 1);

    const shards = try allocator.alloc(?*const NameMap.Shard, shard_count);
    try tx.createdSlice(shards);
    try tx.droppedSlice(old.shards);

    // by shard, then id
    std.mem.sortUnstable(NameChange, changes, mask, struct {
        fn lessThan(m: u32, a: NameChange, b: NameChange) bool {
            if (a.hash & m != b.hash & m) {
                return a.hash & m < b.hash & m;
            }
            return a.id < b.id;
        }
    }.lessThan);

    var entries: std.ArrayList(NameMap.Entry) = .empty;
    defer entries.deinit(allocator);

    var c: usize = 0;
    for (shards, 0..) |*shard, s| {
        const group_start = c;
        while (c < changes.len and changes[c].hash & mask == s) {
            c += 1;
        }
        const group = changes[group_start..c];

        // When growing, a shard's entries come from the old shard that has
        // the same low bits.
        const source: ?*const NameMap.Shard = if (old.shards.len == 0) null else old.shards[s & (old.shards.len - 1)];
        if (grow == false and group.len == 0) {
            shard.* = source;
            continue;
        }

        entries.clearRetainingCapacity();
        if (source) |src| {
            try entries.ensureTotalCapacity(allocator, src.count + group.len);
            for (src.entries()) |entry| {
                if (entry.id == none or entry.hash & mask != s or isRemoved(group, entry.id)) {
                    continue;
                }
                entries.appendAssumeCapacity(entry);
            }
            if (grow == false) {
                try tx.dropped(src);
            }
        }
        try entries.ensureUnusedCapacity(allocator, group.len);
        for (group) |name_change| {
            if (name_change.added) {
                entries.appendAssumeCapacity(.{ .hash = name_change.hash, .id = name_change.id });
            }
        }

        shard.* = null;
        if (entries.items.len != 0) {
            const new_shard = try NameMap.Shard.create(allocator, entries.items);
            try tx.created(new_shard);
            shard.* = new_shard;
        }
    }

    if (grow) {
        for (old.shards) |maybe_shard| {
            if (maybe_shard) |shard| {
                try tx.dropped(shard);
            }
        }
    }

    return .{ .shards = shards, .count = @intCast(count) };
}

// group is sorted by id
fn isRemoved(group: []const NameChange, id: u32) bool {
    var lo: usize = 0;
    var hi: usize = group.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (group[mid].id < id) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo < group.len and group[lo].id == id and group[lo].added == false;
}

fn buildForward(self: *Transition) !Forward {
    const allocator = self.allocator;
    const tx = &self.tx;
    const old = self.old.forward;

    const docs = self.docs.items;
    if (docs.len == 0) {
        return old;
    }
    // sorted by fillAdds
    std.debug.assert(std.sort.isSorted(DocChange, docs, {}, DocChange.lessThan));

    var pages: Forward.Pages.Editor = try .init(allocator, old.pages);
    defer pages.deinit(allocator);

    const chunk_len = Forward.chunk_len;
    var postings = old.postings;

    var start: usize = 0;
    while (start < docs.len) {
        const index = docs[start].id >> Forward.chunk_bits;
        var end = start + 1;
        while (end < docs.len and docs[end].id >> Forward.chunk_bits == index) {
            std.debug.assert(docs[end].id != docs[end - 1].id);
            end += 1;
        }
        const group = docs[start..end];
        start = end;

        const old_chunk = old.chunk(index);
        const old_total: usize = if (old_chunk) |chunk| chunk.offsets[chunk_len] else 0;
        var total = old_total;
        for (group) |doc| {
            if (old_chunk) |chunk| {
                total -= chunk.get(doc.id & (chunk_len - 1)).len;
            }
            total += doc.len;
        }
        postings = postings - old_total + total;

        if (old_chunk == null and total == 0) {
            continue;
        }

        const slot = try pages.ptr(tx, index);
        if (old_chunk) |chunk| {
            try tx.dropped(chunk);
        }
        if (total == 0) {
            slot.* = null;
            continue;
        }

        const chunk = try Forward.Chunk.create(allocator, total);
        try tx.created(chunk);
        slot.* = chunk;

        const out = @constCast(chunk.ids());
        var n: u32 = 0;
        var g: usize = 0;
        for (0..chunk_len) |i| {
            chunk.offsets[i] = n;
            if (g < group.len and group[g].id & (chunk_len - 1) == i) {
                for (self.refs.items[group[g].start..][0..group[g].len]) |ref| {
                    out[n] = if (ref & pending_ref == 0) ref else self.deltas.items[ref & ~pending_ref].id;
                    std.debug.assert(out[n] != none);
                    n += 1;
                }
                g += 1;
            } else if (old_chunk) |source| {
                const ids = source.get(i);
                @memcpy(out[n..][0..ids.len], ids);
                n += @intCast(ids.len);
            }
        }
        std.debug.assert(n == total);
    }

    return .{ .pages = try pages.finish(tx), .postings = postings };
}

fn sortDocs(docs: []u32) void {
    if (std.sort.isSorted(u32, docs, {}, std.sort.asc(u32)) == false) {
        std.mem.sortUnstable(u32, docs, {}, std.sort.asc(u32));
    }
}

// name:a/b => name:a, name:a => name
pub fn parentKey(key: []const u8, sep: u8) []const u8 {
    const name_end = std.mem.indexOfScalar(u8, key, 0) orelse return key;
    const pos = std.mem.lastIndexOfScalar(u8, key[name_end + 1 ..], sep) orelse return key[0..name_end];
    return key[0 .. name_end + 1 + pos];
}
