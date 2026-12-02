const fdb = @import("facetdb");

db_path: [:0]const u8,
hierarchy_sep: u8 = 0,
sync: fdb.Sync = .normal,
id_mode: fdb.IdMode = .raw,

// Facts with these name's are not indexed as a set. Their value are numeric
// and they can be used to sort the query results
sort_fields: []const []const u8 = &.{},
