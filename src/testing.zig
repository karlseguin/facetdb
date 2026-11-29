const std = @import("std");

pub const allocator = std.testing.allocator;
pub const expectError = std.testing.expectError;
pub const expectEqualSlices = std.testing.expectEqualSlices;

// we wrap roaring's allocation so we can track them (atomically: some tests
// query from several threads)
var roaring_live: std.atomic.Value(usize) = .init(0);
var roaring_hooked: bool = false;
var roaring_recorded: usize = 0;

test "tests:beforeAll" {
    const Wrap = struct {
        fn malloc(n: usize) callconv(.c) ?*anyopaque {
            const ptr = std.c.malloc(n);
            if (ptr != null) _ = roaring_live.fetchAdd(1, .monotonic);
            return ptr;
        }
        fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
            const ptr = std.c.calloc(n, size);
            if (ptr != null) _ = roaring_live.fetchAdd(1, .monotonic);
            return ptr;
        }
        fn realloc(old: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
            const ptr = std.c.realloc(old, n);
            if (old == null and ptr != null) _ = roaring_live.fetchAdd(1, .monotonic);
            return ptr;
        }
        fn alignedMalloc(alignment: usize, n: usize) callconv(.c) ?*anyopaque {
            var ptr: ?*anyopaque = null;
            if (std.c.posix_memalign(&ptr, alignment, n) != 0) {
                return null;
            }
            _ = roaring_live.fetchAdd(1, .monotonic);
            return ptr;
        }
        fn free(ptr: ?*anyopaque) callconv(.c) void {
            if (ptr != null) {
                _ = roaring_live.fetchSub(1, .monotonic);
            }
            std.c.free(ptr);
        }
    };

    @import("roaring_c").roaring_init_memory_hook(.{
        .malloc = Wrap.malloc,
        .realloc = Wrap.realloc,
        .calloc = Wrap.calloc,
        .free = Wrap.free,
        .aligned_malloc = Wrap.alignedMalloc,
        .aligned_free = Wrap.free,
    });
}

test "tests:beforeEach" {
    roaring_recorded = roaring_live.load(.monotonic);
}

test "tests:afterEach" {
    try std.testing.expectEqual(roaring_recorded, roaring_live.load(.monotonic));
}

pub fn expectEqual(expected: anytype, actual: anytype) !void {
    const type_actual: std.lang.Type = @typeInfo(@TypeOf(actual));
    switch (type_actual) {
        .array => |arr| if (arr.child == u8) {
            return std.testing.expectEqualStrings(expected, &actual);
        },
        .pointer => |ptr| if (ptr.child == u8) {
            return std.testing.expectEqualStrings(expected, actual);
        } else if (comptime isStringArray(ptr.child)) {
            return std.testing.expectEqualStrings(expected, actual);
        } else if (ptr.child == []u8 or ptr.child == []const u8) {
            return expectStrings(expected, actual);
        },
        .@"struct" => |structType| {
            inline for (structType.field_names) |field| {
                try expectEqual(@field(expected, field), @field(actual, field));
            }
            return;
        },
        .@"union" => |union_info| {
            if (union_info.tag_type == null) {
                @compileError("Unable to compare untagged union values");
            }
            const Tag = std.meta.Tag(@TypeOf(expected));

            const expectedTag = @as(Tag, expected);
            const actualTag = @as(Tag, actual);
            try expectEqual(expectedTag, actualTag);

            inline for (union_info.field_names) |fld| {
                if (std.mem.eql(u8, fld, @tagName(actualTag))) {
                    try expectEqual(@field(expected, fld), @field(actual, fld));
                    return;
                }
            }
            unreachable;
        },
        else => {},
    }
    return std.testing.expectEqual(expected, actual);
}
fn expectStrings(expected: []const []const u8, actual: anytype) !void {
    try expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try std.testing.expectEqualStrings(e, a);
    }
}

fn isStringArray(comptime T: type) bool {
    if (!is(.array)(T) and !isPtrTo(.array)(T)) {
        return false;
    }
    return std.meta.Elem(T) == u8;
}

const TraitFn = fn (type) bool;
fn is(comptime id: std.builtin.TypeId) TraitFn {
    const Closure = struct {
        fn trait(comptime T: type) bool {
            return id == @typeInfo(T);
        }
    };
    return Closure.trait;
}

fn isPtrTo(comptime id: std.builtin.TypeId) TraitFn {
    const Closure = struct {
        fn trait(comptime T: type) bool {
            if (!comptime isSingleItemPtr(T)) return false;
            return id == @typeInfo(std.meta.Child(T));
        }
    };
    return Closure.trait;
}

fn isSingleItemPtr(comptime T: type) bool {
    if (comptime is(.pointer)(T)) {
        return @typeInfo(T).pointer.size == .one;
    }
    return false;
}
