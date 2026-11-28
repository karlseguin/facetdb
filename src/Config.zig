const Config = @This();

db_path: [:0]const u8,
hierarchy_sep: u8 = 0,

// Facet names whose children are cached at startup, at every level.
preload_children: []const []const u8 = &.{},
