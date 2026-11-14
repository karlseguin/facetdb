const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn StringHashMap(comptime V: type) type {
    return HashMap([]const u8, V, std.hash_map.StringContext);
}

pub fn AutoHashMap(comptime K: type, comptime V: type) type {
    return HashMap(K, V, std.hash_map.AutoContext(K));
}

pub fn HashMap(comptime K: type, comptime V: type, comptime Context: type) type {
    const Map = std.HashMapUnmanaged(K, V, Context, std.hash_map.default_max_load_percentage);
    return struct {
        io: Io,
        map: Map,
        mutex: Io.RwLock,

        const Self = @This();

        pub fn init(io: Io) Self {
            return .{
                .io = io,
                .map = .empty,
                .mutex = .init,
            };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.map.deinit(allocator);
        }

        pub fn get(self: *Self, key: K) ?V {
            self.mutex.lockSharedUncancelable(self.io);
            defer self.mutex.unlockShared(self.io);
            return self.map.get(key);
        }

        pub fn contains(self: *Self, key: K) bool {
            self.mutex.lockSharedUncancelable(self.io);
            defer self.mutex.unlockShared(self.io);
            return self.map.contains(key);
        }

        pub fn fetchRemove(self: *Self, key: K) ?Map.KV {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.map.fetchRemove(key);
        }

        pub fn put(self: *Self, allocator: Allocator, key: K, value: V) !void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.map.put(allocator, key, value);
        }

        pub fn lock(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
        }

        pub fn unlock(self: *Self) void {
            self.mutex.unlock(self.io);
        }

        pub fn lockShared(self: *Self) void {
            self.mutex.lockSharedUncancelable(self.io);
        }

        pub fn unlockShared(self: *Self) void {
            self.mutex.unlockShared(self.io);
        }
    };
}
