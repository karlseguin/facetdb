const Query = @This();

diag: Diagnostic = .{},
clauses: []const Clause = &.{},

pub const Clause = struct {
    name: []const u8,
    values: []const []const u8,
};

pub const Diagnostic = struct {
    ok: bool = true,
    index_len: usize = 0,
};
