const fdb = @import("facetdb");

db_path: [:0]const u8,
hierarchy_sep: u8 = 0,
sync: fdb.Sync = .normal,
id_mode: fdb.IdMode = .raw,
// What payloads are. Unlike the id mode, it isn't stored: it only decides
// what writes check and whether queries can return payloads as JSON. So
// json_checked only vouches for payloads written while it's set.
payload_mode: fdb.PayloadMode = .bytes,
// The most memory, in bytes, that recently returned payloads (and the absence
// of one) are kept in, so that queries don't read them from SQLite again. 0
// for no cache. An update only invalidates the payloads it changes.
payload_cache_size: usize = fdb.default_payload_cache_size,

// Facts with these name's are not indexed as a set. Their value are numeric
// and they can be used to sort the query results
sort_fields: []const []const u8 = &.{},

// Full text search (Query.text, see text.zig). Facets with these names are text
// to search, not sets. Like a sort field, a document has one value per field
// (adding one replaces it). The first is the title: what the document is
// called. It ranks higher than the other fields: a word found in it counts
// twice as much, a title with the query's words together, in order, ranks
// first, and a shorter title ranks a little higher. hierarchy_sep must be 0 or
// an ASCII byte from 0x03 to 0x7F that isn't a letter or a digit
// (InvalidHierarchySep). At most 127 fields (TooManyTextFields). A text field
// can't be empty, repeated, a sort field or one of text_categories and
// text_attributes. Those can't be empty, repeated, in both lists, sort fields,
// or given without text fields (InvalidTextFields). The empty facet name is
// reserved for the text index (InvalidFacetName).
text_fields: []const []const u8 = &.{},
// Facets whose values (e.g. "category:alcohol/wine") name what a document
// is. Text that names one finds its documents, and ranks the documents that
// are what the query names first: "beer" is beer, not root beer.
text_categories: []const []const u8 = &.{},
// Facets whose values describe a document ("ingredient:meat/chicken",
// "diet:vegan"). Text that names one finds its documents too.
text_attributes: []const []const u8 = &.{},

// Facets whose name matches one of these can be filtered on, but not
// counted. Asking for their values is an error (IsolatedFacet). They
// don't slow down counting other facets. A pattern is a name, or a prefix
// ending with '*' ("fav:*").
isolated: []const []const u8 = &.{},
