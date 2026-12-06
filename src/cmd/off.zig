// How the Open Food Facts databases are opened (see scripts/off).
const fdb = @import("facetdb");

// With text (scripts/off/export.mjs --text): the product's name, brand and
// description are searchable, as are the values of the facets that
// scripts/off/taxonomy.mjs gives them.
pub fn textConfig(db_path: [:0]const u8) fdb.Config {
    return .{
        .db_path = db_path,
        .hierarchy_sep = '/',
        .text_fields = &.{ "title", "brand_name", "description" },
        .text_categories = &.{"category"},
        .text_attributes = &.{ "ingredient", "diet", "label" },
    };
}
