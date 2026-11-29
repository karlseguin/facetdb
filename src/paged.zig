const std = @import("std");

const Allocator = std.mem.Allocator;

// A list of allocations to free later.
pub const Garbage = struct {
    items: std.ArrayList(Item) = .empty,

    const Item = struct {
        len: usize,
        ptr: *anyopaque,
        free: *const fn (ptr: *anyopaque, len: usize, allocator: Allocator) void,
    };

    // ptr is a *T. T.destroy(allocator) is used if it exists.
    pub fn add(self: *Garbage, allocator: Allocator, ptr: anytype) !void {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        try self.items.append(allocator, .{ .ptr = @ptrCast(@constCast(ptr)), .len = 1, .free = one(T) });
    }

    pub fn addSlice(self: *Garbage, allocator: Allocator, slice: anytype) !void {
        if (slice.len == 0) {
            return;
        }
        const T = @typeInfo(@TypeOf(slice)).pointer.child;
        try self.items.append(allocator, .{ .ptr = @ptrCast(@constCast(slice.ptr)), .len = slice.len, .free = many(T) });
    }

    pub fn destroyNow(allocator: Allocator, ptr: anytype) void {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        one(T)(@ptrCast(@constCast(ptr)), 1, allocator);
    }

    // Frees every allocation, and the list.
    pub fn free(self: *Garbage, allocator: Allocator) void {
        for (self.items.items) |item| {
            item.free(item.ptr, item.len, allocator);
        }
        self.deinit(allocator);
    }

    // Frees the list only.
    pub fn deinit(self: *Garbage, allocator: Allocator) void {
        self.items.deinit(allocator);
        self.items = .empty;
    }

    fn one(comptime T: type) *const fn (*anyopaque, usize, Allocator) void {
        return struct {
            fn free(ptr: *anyopaque, _: usize, allocator: Allocator) void {
                const typed: *T = @ptrCast(@alignCast(ptr));
                if (comptime hasDestroy(T)) {
                    typed.destroy(allocator);
                } else {
                    allocator.destroy(typed);
                }
            }
        }.free;
    }

    fn many(comptime T: type) *const fn (*anyopaque, usize, Allocator) void {
        return struct {
            fn free(ptr: *anyopaque, len: usize, allocator: Allocator) void {
                const typed: [*]T = @ptrCast(@alignCast(ptr));
                allocator.free(typed[0..len]);
            }
        }.free;
    }

    fn hasDestroy(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "destroy"),
            else => false,
        };
    }
};

// What building generation N+1 from generation N allocated (fresh) and what
// of generation N it no longer uses (replaced).
pub const Tracker = struct {
    allocator: Allocator,
    // on abort: free, on commit: forget
    fresh: Garbage = .{},
    // on abort: forget, on commit free when safe
    replaced: Garbage = .{},

    pub fn created(self: *Tracker, ptr: anytype) !void {
        self.fresh.add(self.allocator, ptr) catch |err| {
            // Callers don't need a errdefer, we free it for them
            Garbage.destroyNow(self.allocator, ptr);
            return err;
        };
    }

    pub fn createdSlice(self: *Tracker, slice: anytype) !void {
        self.fresh.addSlice(self.allocator, slice) catch |err| {
            self.allocator.free(slice);
            return err;
        };
    }

    pub fn dropped(self: *Tracker, ptr: anytype) !void {
        return self.replaced.add(self.allocator, ptr);
    }

    pub fn droppedSlice(self: *Tracker, slice: anytype) !void {
        return self.replaced.addSlice(self.allocator, slice);
    }

    pub fn abort(self: *Tracker) void {
        self.fresh.free(self.allocator);
        self.replaced.deinit(self.allocator);
    }
};

// An array of T split into pages of 1 << bits, with a directory of page
// pointers. A new generation copies the directory (8 bytes per page) and
// only the pages it writes to.
pub fn Paged(comptime T: type, comptime bits: comptime_int, comptime empty: T) type {
    return struct {
        pub const page_len: usize = 1 << bits;
        pub const Page = [page_len]T;

        const Self = @This();

        pages: []const ?*const Page = &.{},

        pub fn get(self: Self, i: usize) T {
            const p = i >> bits;
            if (p >= self.pages.len) {
                return empty;
            }
            const page = self.pages[p] orelse return empty;
            return page[i & (page_len - 1)];
        }

        // Number of indexes covered by the directory.
        pub fn capacity(self: Self) usize {
            return self.pages.len << bits;
        }

        // Frees the pages and the directory, not what the Ts point to.
        pub fn destroy(self: Self, allocator: Allocator) void {
            for (self.pages) |maybe_page| {
                if (maybe_page) |page| {
                    allocator.destroy(page);
                }
            }
            allocator.free(self.pages);
        }

        pub const Editor = struct {
            old: Self,
            pages: std.ArrayList(?*const Page) = .empty,
            // pages[i] was allocated by this editor, and can be written to
            owned: std.DynamicBitSetUnmanaged = .{},

            pub fn init(allocator: Allocator, old: Self) !Editor {
                var pages: std.ArrayList(?*const Page) = .empty;
                errdefer pages.deinit(allocator);
                try pages.appendSlice(allocator, old.pages);
                return .{
                    .old = old,
                    .pages = pages,
                    .owned = try .initEmpty(allocator, old.pages.len),
                };
            }

            pub fn deinit(self: *Editor, allocator: Allocator) void {
                self.pages.deinit(allocator);
                self.owned.deinit(allocator);
            }

            pub fn get(self: *const Editor, i: usize) T {
                return (Self{ .pages = self.pages.items }).get(i);
            }

            pub fn capacity(self: *const Editor) usize {
                return self.pages.items.len << bits;
            }

            // A writable pointer to index i.
            pub fn ptr(self: *Editor, tx: *Tracker, i: usize) !*T {
                const allocator = tx.allocator;
                const p = i >> bits;
                if (p >= self.pages.items.len) {
                    try self.owned.resize(allocator, p + 1, false);
                    try self.pages.appendNTimes(allocator, null, p + 1 - self.pages.items.len);
                }
                if (self.owned.isSet(p)) {
                    return &@constCast(self.pages.items[p].?)[i & (page_len - 1)];
                }

                const page = try allocator.create(Page);
                try tx.created(page);
                if (self.pages.items[p]) |existing| {
                    try tx.dropped(existing);
                    page.* = existing.*;
                } else {
                    page.* = @splat(empty);
                }
                self.pages.items[p] = page;
                self.owned.set(p);
                return &page[i & (page_len - 1)];
            }

            // The new array. The editor still needs to be deinit'd.
            pub fn finish(self: *Editor, tx: *Tracker) !Self {
                const pages = try self.pages.toOwnedSlice(tx.allocator);
                try tx.createdSlice(pages);
                try tx.droppedSlice(self.old.pages);
                return .{ .pages = pages };
            }
        };
    };
}
