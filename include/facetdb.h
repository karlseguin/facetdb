// facetdb C API. Build with `zig build lib`: zig-out/lib/libfacetdb.so, and
// libfacetdb.a, which has every symbol but facetdb_* local (its SQLite
// doesn't clash with another one in the program).
//
// Every function that can fail returns FACETDB_OK (0) on success, or one of
// the FACETDB_ERR_* codes. facetdb_error_name turns a code into a name
// ("FacetTooLong", "UnknownSortField", ...).
//
// Strings are length-prefixed and need not be null-terminated, even the
// database path. Strings passed in are only read during the call. Strings in a
// result are valid until it is freed.
//
// Arrays passed in are a pointer and a _len. The pointer may be NULL when the
// len is 0 (so a zeroed struct is a valid empty one), and is otherwise
// InvalidArgument.
//
// A database can be used from multiple threads.
#ifndef FACETDB_H
#define FACETDB_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct facetdb_database facetdb_database;

typedef struct {
	uint32_t len;
	const char *ptr;
} facetdb_string;

typedef struct {
	facetdb_string name;
	facetdb_string value;
} facetdb_facet;

// How documents are identified. Fixed when the database is created and re-opening
// it in another mode is an error (IdModeMismatch).
enum {
	// The caller's uint32_t is the document id. Best for dense ids since holes
	// cost memory. Use facetdb_insert, facetdb_patch and facetdb_delete.
	FACETDB_ID_RAW = 0,
	// Documents are identified by an opaque key of 1 to FACETDB_MAX_KEY_LEN
	// bytes, mapped to a dense internal id that's reused once the document is
	// deleted. Use facetdb_insert_key, facetdb_patch_key and
	// facetdb_delete_key; results have keys.
	FACETDB_ID_MAPPED = 1,
};

#define FACETDB_MAX_KEY_LEN 512

// What a document's payload is: bytes stored with it, which queries can
// return (FACETDB_RESULTS_PAYLOADS). Not stored: it only decides what writes
// check and whether queries can put payloads in JSON.
enum {
	FACETDB_PAYLOAD_BYTES = 0,
	// JSON, which the caller guarantees (it isn't checked). Queries can
	// return payloads in JSON (FACETDB_FORMAT_JSON).
	FACETDB_PAYLOAD_JSON = 1,
	// JSON, checked when a change is queued (InvalidJson). Only what's
	// written in this mode: a payload written before, in another one, is
	// returned as it is.
	FACETDB_PAYLOAD_JSON_CHECKED = 2,
};

// A longer payload is PayloadTooLong
#define FACETDB_MAX_PAYLOAD_LEN (16 * 1024 * 1024)
// The most bytes of payloads in a result, and the longest facetdb_result.json
// (ResultTooLarge): a page of big payloads can be more.
#define FACETDB_MAX_RESULT_LEN 2147483647
// facetdb_config.payload_cache_size when it's 0: 64MB
#define FACETDB_DEFAULT_PAYLOAD_CACHE_SIZE (64 * 1024 * 1024)

// How durable a queued change is.
enum {
	// Survives the process crashing. If the OS crashes (or the power fails),
	// the last commits can be lost, but the database is never corrupted.
	// Only checkpoints are fsync'd.
	FACETDB_SYNC_NORMAL = 0,
	// Every commit is fsync'd so nothing committed is ever lost. To maintain
	// performance, should be used with facetdb_changes to only have one fsync
	// per batch.
	FACETDB_SYNC_FULL = 1,
};

typedef struct {
	facetdb_string db_path; // the SQLite database file, created if missing
	char hierarchy_sep; // 0 for none, e.g. '/' makes "tea/green" a child of "tea"
	// Facets with these names aren't indexed as sets. Their value is numeric
	// and queries can sort by them.
	const facetdb_string *sort_fields;
	uint32_t sort_fields_len;
	// Facets whose name matches one of these can be filtered on, but not
	// counted. Asking for their values is an error (IsolatedFacet). They
	// don't slow down counting other facets. A pattern is a name, or a prefix
	// ending with '*' ("fav:*"). Anything else is InvalidIsolatedPattern.
	const facetdb_string *isolated;
	uint32_t isolated_len;
	// Full text search (facetdb_query.text). Facets with these names are text
	// to search, not sets. Like a sort field, a document has one value per
	// field (adding one replaces it). The first is the title: what the document
	// is called. It ranks higher than the other fields: a word found in it
	// counts twice as much, a title with the query's words together, in order,
	// ranks first, and a shorter title ranks a little higher. hierarchy_sep
	// must be 0 or an ASCII byte from 0x03 to 0x7F that isn't a letter or a
	// digit (InvalidHierarchySep). At most 127 fields (TooManyTextFields). A
	// text field can't be empty, repeated, a sort field or one of
	// text_categories and text_attributes. Those can't be empty, repeated, in
	// both lists, sort fields, or given without text fields
	// (InvalidTextFields). With text fields, the empty facet name is reserved
	// for the text index (InvalidFacetName).
	const facetdb_string *text_fields;
	uint32_t text_fields_len;
	// Facets whose values (e.g. "category:alcohol/wine") name what a document
	// is. Text that names one finds its documents, and ranks those that are
	// what the query names first: "beer" is beer, not root beer.
	const facetdb_string *text_categories;
	uint32_t text_categories_len;
	// Facets whose values describe a document ("ingredient:chicken",
	// "diet:vegan"). Text that names one finds its documents too.
	const facetdb_string *text_attributes;
	uint32_t text_attributes_len;
	uint8_t id_mode; // FACETDB_ID_*
	uint8_t sync;    // FACETDB_SYNC_*
	uint8_t payload_mode; // FACETDB_PAYLOAD_*
	// The most memory, in bytes, that recently returned payloads are kept in,
	// so that queries don't read them from SQLite again. 0 for the default
	// (FACETDB_DEFAULT_PAYLOAD_CACHE_SIZE), negative for no cache. An update
	// only drops the payloads it changes.
	int64_t payload_cache_size;
} facetdb_config;

// Values within a clause are OR'd, clauses are AND'd.
typedef struct {
	facetdb_string name;
	const facetdb_string *values;
	uint32_t values_len;
} facetdb_clause;

enum {
	FACETDB_ORDER_NAME = 0,
	FACETDB_ORDER_COUNT = 1, // highest first, then by name
};

// Asks for the counts of a facet's values (the children of `parent`, or the
// facet's top level when parent is empty).
typedef struct {
	facetdb_string name;
	facetdb_string parent;
	uint32_t limit;     // 0 for every value
	uint32_t min_count; // values with fewer documents are left out (1 hides empty ones)
	uint8_t order;      // FACETDB_ORDER_*
	// 0 (a zeroed struct) counts as if the query had no clause for this facet,
	// so a checkbox list still shows what ticking another value would add.
	// Non-zero applies every clause, this facet's too.
	uint8_t conjunctive;
} facetdb_facet_request;

// What identifies each document of a result.
enum {
	// facetdb_result.docs (FACETDB_ID_RAW) or keys (FACETDB_ID_MAPPED)
	FACETDB_RESULTS_IDS = 0,
	// facetdb_result.payloads too
	FACETDB_RESULTS_PAYLOADS = 1,
};

enum {
	FACETDB_FORMAT_STRUCT = 0,
	// facetdb_result.json too: the whole result as one JSON object, to send
	// as is:
	//   {"total":2,"generation":7,"partial":false,"text_ignored":false,
	//    "results":[...],
	//    "facets":[{"name":"category","parent":"","values":[
	//      {"value":"tea","count":2,"has_children":true}]}]}
	// results are the ids (numbers) or keys (strings), or the payloads as
	// they are (null for a document without one), which needs a JSON
	// payload_mode (PayloadsNotJson). facets are in the order of
	// facetdb_query.facets. Invalid UTF-8 in keys and facets becomes U+FFFD.
	// It's at most FACETDB_MAX_RESULT_LEN bytes (ResultTooLarge).
	FACETDB_FORMAT_JSON = 1,
};

typedef struct {
	uint32_t limit; // 0 to only get the total and facets
	uint32_t offset;
	// One of the config's sort_fields, len 0 for doc id order. Ties are in doc
	// id order (in FACETDB_ID_MAPPED, the internal ids': not the keys').
	facetdb_string sort_field;
	uint8_t sort_desc;
	const facetdb_clause *clauses;
	uint32_t clauses_len;
	const facetdb_facet_request *facets;
	uint32_t facets_len;
	// Full text search, len 0 for none. Only documents that match every word
	// (or, when the clauses leave none of those, any word:
	// facetdb_result.partial), as if it were another clause. Ranked:
	// documents matching every word first, then those that are what the query
	// names, then the best matches (or, with a sort_field, in its order). Text
	// without words to search for ("the") is ignored. Without
	// config.text_fields, it's an error (NoTextFields).
	facetdb_string text;
	uint8_t results; // FACETDB_RESULTS_*
	uint8_t format;  // FACETDB_FORMAT_*
} facetdb_query;

typedef struct {
	facetdb_string value;
	uint32_t count;
	uint8_t has_children;
} facetdb_value;

typedef struct {
	facetdb_string name;
	facetdb_string parent;
	const facetdb_value *values;
	uint32_t values_len;
} facetdb_panel;

typedef struct {
	uint32_t total; // number of matching documents
	uint64_t generation;
	const uint32_t *docs; // FACETDB_ID_RAW (docs_len is 0 otherwise)
	uint32_t docs_len;
	const facetdb_string *keys; // FACETDB_ID_MAPPED (keys_len is 0 otherwise)
	uint32_t keys_len;
	const facetdb_panel *panels; // one per facetdb_query.facets, in the same order
	uint32_t panels_len;
	// No document matched every word of facetdb_query.text, these match some
	uint8_t partial;
	// facetdb_query.text had no words to search for ("the", "a"): it was
	// ignored, as if there was no text
	uint8_t text_ignored;
	// FACETDB_RESULTS_PAYLOADS: one per doc or key, len 0 for a document
	// without one. Payloads are read after the query: an update since
	// `generation` can make one newer, or missing.
	const facetdb_string *payloads;
	uint32_t payloads_len;
	facetdb_string json; // FACETDB_FORMAT_JSON
	void *handle; // private
} facetdb_result;

typedef struct {
	facetdb_string name;
	facetdb_string value;
	uint64_t count;
} facetdb_child;

typedef struct {
	const facetdb_child *children;
	uint32_t len;
	void *handle; // private
} facetdb_children_result;

// Error codes. A code keeps its number in every version: new ones are added
// at the end.
#define FACETDB_OK                           0
#define FACETDB_ERR_OUT_OF_MEMORY            1
#define FACETDB_ERR_INVALID_ARGUMENT         2
#define FACETDB_ERR_INVALID_ID_MODE          3
#define FACETDB_ERR_INVALID_SYNC             4
#define FACETDB_ERR_INVALID_PAYLOAD_MODE     5
#define FACETDB_ERR_INVALID_ISOLATED_PATTERN 6
#define FACETDB_ERR_INVALID_TEXT_FIELDS      7
#define FACETDB_ERR_TOO_MANY_TEXT_FIELDS     8
#define FACETDB_ERR_INVALID_HIERARCHY_SEP    9
#define FACETDB_ERR_ID_MODE_MISMATCH         10
#define FACETDB_ERR_UNSUPPORTED_FORMAT       11
#define FACETDB_ERR_INVALID_DATA             12
#define FACETDB_ERR_INVALID_HIERARCHY        13
#define FACETDB_ERR_WRONG_ID_MODE            14
#define FACETDB_ERR_INVALID_KEY              15
#define FACETDB_ERR_KEY_TOO_LONG             16
#define FACETDB_ERR_INVALID_FACET_NAME       17
#define FACETDB_ERR_FACET_TOO_LONG           18
#define FACETDB_ERR_NAME_TOO_LONG            19
#define FACETDB_ERR_PATCH_TOO_LARGE          20
#define FACETDB_ERR_INVALID_SORT_VALUE       21
#define FACETDB_ERR_PAYLOAD_TOO_LONG         22
#define FACETDB_ERR_INVALID_JSON             23
#define FACETDB_ERR_UNKNOWN_SORT_FIELD       24
#define FACETDB_ERR_ISOLATED_FACET           25
#define FACETDB_ERR_NO_TEXT_FIELDS           26
#define FACETDB_ERR_INVALID_RESULTS          27
#define FACETDB_ERR_INVALID_FORMAT           28
#define FACETDB_ERR_PAYLOADS_NOT_JSON        29
#define FACETDB_ERR_RESULT_TOO_LARGE         30
#define FACETDB_ERR_STORAGE_LOCKED           31
#define FACETDB_ERR_STORAGE_FULL             32
#define FACETDB_ERR_STORAGE_IO               33
#define FACETDB_ERR_STORAGE_CORRUPTED        34
#define FACETDB_ERR_STORAGE_CANT_OPEN        35
#define FACETDB_ERR_STORAGE_NOT_A_DATABASE   36
#define FACETDB_ERR_STORAGE_MEMORY           37
#define FACETDB_ERR_STORAGE_UNKNOWN          38

// The code's name, e.g. "UnknownSortField" for FACETDB_ERR_UNKNOWN_SORT_FIELD,
// or "Unknown" for a code this version doesn't have. The string is static.
const char *facetdb_error_name(int err);

int facetdb_open(const facetdb_config *config, facetdb_database **out);
// No other thread may be using the database, and every result must be freed.
void facetdb_close(facetdb_database *db);

// Queues the document, replacing what it had. Not visible until facetdb_update.
// A document without facets is deleted. With text fields, a facet's name can't
// be empty (InvalidFacetName). A NULL or empty payload means it has none.
int facetdb_insert(facetdb_database *db, uint32_t id, const facetdb_facet *facets, uint32_t len,
	const facetdb_string *payload);
// Queues changes to the document's facets. It isn't visible until update.
// Removes are applied first and an empty value removes every value of that
// facet. Sort fields and text fields have one value, so adding one replaces the
// old one (if there is any). If the document doesn't exist, it's created. If it
// has no more facets, it's deleted, payload included. A NULL payload keeps the
// document's, an empty one removes it.
int facetdb_patch(facetdb_database *db, uint32_t id,
	const facetdb_facet *add, uint32_t add_len,
	const facetdb_facet *remove, uint32_t remove_len,
	const facetdb_string *payload);
int facetdb_delete(facetdb_database *db, uint32_t id);

// facetdb_insert, facetdb_patch and facetdb_delete for FACETDB_ID_MAPPED.
// A key is 1 to FACETDB_MAX_KEY_LEN bytes (InvalidKey, KeyTooLong).
int facetdb_insert_key(facetdb_database *db, facetdb_string key, const facetdb_facet *facets, uint32_t len,
	const facetdb_string *payload);
int facetdb_patch_key(facetdb_database *db, facetdb_string key,
	const facetdb_facet *add, uint32_t add_len,
	const facetdb_facet *remove, uint32_t remove_len,
	const facetdb_string *payload);
int facetdb_delete_key(facetdb_database *db, facetdb_string key);

// A group of changes queued atomically. Each add validates its change like the
// single-document functions do and one that fails isn't added while the others
// are.
typedef struct facetdb_changes facetdb_changes;

int facetdb_changes_new(facetdb_database *db, facetdb_changes **out);
// Discards whatever wasn't committed.
void facetdb_changes_free(facetdb_changes *changes);

int facetdb_changes_insert(facetdb_changes *changes, uint32_t id, const facetdb_facet *facets, uint32_t len,
	const facetdb_string *payload);
int facetdb_changes_patch(facetdb_changes *changes, uint32_t id,
	const facetdb_facet *add, uint32_t add_len,
	const facetdb_facet *remove, uint32_t remove_len,
	const facetdb_string *payload);
int facetdb_changes_delete(facetdb_changes *changes, uint32_t id);

int facetdb_changes_insert_key(facetdb_changes *changes, facetdb_string key, const facetdb_facet *facets, uint32_t len,
	const facetdb_string *payload);
int facetdb_changes_patch_key(facetdb_changes *changes, facetdb_string key,
	const facetdb_facet *add, uint32_t add_len,
	const facetdb_facet *remove, uint32_t remove_len,
	const facetdb_string *payload);
int facetdb_changes_delete_key(facetdb_changes *changes, facetdb_string key);

// Queues them all in one commit (still not visible until facetdb_update).
// On success the changes is empty and can be reused; on error nothing was
// queued.
int facetdb_changes_commit(facetdb_changes *changes);

// Applies everything queued and publishes a new snapshot.
int facetdb_update(facetdb_database *db);

// On success, the result must be freed with facetdb_result_free.
int facetdb_query_run(facetdb_database *db, const facetdb_query *query, facetdb_result *out);
void facetdb_result_free(facetdb_result *result);

// The direct children of a facet value, sorted by name. An empty value is
// the facet's top level. Must be freed with facetdb_children_free.
int facetdb_children(facetdb_database *db, facetdb_string name, facetdb_string value, facetdb_children_result *out);
void facetdb_children_free(facetdb_children_result *result);

#ifdef __cplusplus
}
#endif

#endif
