# facetdb

An embedded database for faceted search: filter documents by their attributes
and get live counts for every facet. It also does full text search. Results are
ranked, and a search combines with the filters, so the counts follow what was
typed.

- Website and documentation: https://www.facetdb.net
- Live demo: https://www.facetdb.net/demo/

It's written in Zig, with a C API. Most people will want a library:

| Language | Package | Documentation |
|---|---|---|
| Go | [facetdb-go](https://github.com/karlseguin/facetdb-go) | https://www.facetdb.net/library/go/ |
| Node.js | [facetdb-node](https://github.com/karlseguin/facetdb-node) | https://www.facetdb.net/library/node/ |
| Python | [facetdb-python](https://github.com/karlseguin/facetdb-python) | https://www.facetdb.net/library/python/ |

## How it works

A document is an id and a list of `name:value` facets, like `brand:Acme` or
`category:tea/green`. A query is a list of clauses: values within a clause are
OR'd, and clauses are AND'd. A result has a page of document ids, optionally
sorted by a numeric field, and the counts of the values of the facets asked
for.

- **Hierarchies**: with a separator like `/`, `tea/green` is a child of `tea`,
  and filtering on `tea` matches both `tea/green` and `tea/black`.
- **Full text search**: name some facets as text fields and a query can have
  text. It filters like another clause and the facet counts include it.
- **Payloads**: each document can store opaque bytes (or JSON), and a query
  can return them with the ids, so no second store is needed.
- **Storage**: SQLite (bundled) holds the documents and is the source of
  truth. The indexes live in memory and are rebuilt when the database is
  opened.
- **Writes and reads**: an insert, patch or delete is only queued. `update`
  applies everything queued and publishes a new immutable snapshot. Queries
  don't take locks and never see a half-applied update.

## Using the C API

Each [release](https://github.com/karlseguin/facetdb/releases) has a
prebuilt archive for linux (x86_64 and aarch64, glibc) and macOS (x86_64 and
aarch64). It has the shared library (`libfacetdb.so` or `libfacetdb.dylib`),
the static library (`libfacetdb.a`) and the header (`facetdb.h`). The static
library has SQLite and CRoaring in it, but only the `facetdb_*` symbols are
global, so it doesn't clash with another SQLite in the same program.

The header, [include/facetdb.h](include/facetdb.h), documents the API. This
indexes three products, then asks for the teas, cheapest first, with counts
for each brand and tag:

```c
#include <stdio.h>
#include "facetdb.h"

#define S(s) ((facetdb_string){ .len = sizeof(s) - 1, .ptr = s })

int main(void) {
	facetdb_string sorts[] = { S("price") };
	facetdb_config config = {
		.db_path = S("shop.db"),
		.hierarchy_sep = '/',
		.sort_fields = sorts, .sort_fields_len = 1,
	};
	facetdb_database *db;
	int err = facetdb_open(&config, &db);
	if (err) { printf("open: %s\n", facetdb_error_name(err)); return 1; }

	facetdb_facet doc1[] = {
		{ S("category"), S("tea/green") }, { S("brand"), S("Acme") },
		{ S("tag"), S("organic") }, { S("price"), S("12.50") },
	};
	facetdb_facet doc2[] = {
		{ S("category"), S("tea/black") }, { S("brand"), S("Zeta") },
		{ S("tag"), S("organic") }, { S("tag"), S("sale") }, { S("price"), S("8") },
	};
	facetdb_facet doc3[] = {
		{ S("category"), S("coffee") }, { S("brand"), S("Acme") }, { S("price"), S("20") },
	};
	facetdb_insert(db, 1, doc1, 4, NULL);
	facetdb_insert(db, 2, doc2, 5, NULL);
	facetdb_insert(db, 3, doc3, 3, NULL);

	// Changes are persisted, but only visible to queries after an update.
	facetdb_update(db);

	facetdb_string tea[] = { S("tea") };
	facetdb_clause clauses[] = { { S("category"), tea, 1 } };
	facetdb_facet_request facets[] = {
		{ .name = S("brand"), .min_count = 1 },
		{ .name = S("tag"), .min_count = 1, .order = FACETDB_ORDER_COUNT },
	};
	facetdb_query query = {
		.limit = 20,
		.sort_field = S("price"),
		.clauses = clauses, .clauses_len = 1,
		.facets = facets, .facets_len = 2,
	};
	facetdb_result r;
	if ((err = facetdb_query_run(db, &query, &r))) {
		printf("query: %s\n", facetdb_error_name(err));
		return 1;
	}

	printf("total: %u docs:", r.total);
	for (uint32_t i = 0; i < r.docs_len; i++) printf(" %u", r.docs[i]);
	printf("\n");
	for (uint32_t i = 0; i < r.panels_len; i++) {
		const facetdb_panel *p = &r.panels[i];
		printf("%.*s:", (int)p->name.len, p->name.ptr);
		for (uint32_t j = 0; j < p->values_len; j++) {
			printf(" %.*s (%u)", (int)p->values[j].value.len, p->values[j].value.ptr, p->values[j].count);
		}
		printf("\n");
	}

	facetdb_result_free(&r);
	facetdb_close(db);
	return 0;
}
```

```sh
cc -I include example.c lib/libfacetdb.a -o example && ./example
```

```
total: 2 docs: 2 1
brand: Acme (1) Zeta (1)
tag: organic (2) sale (1)
```

## Building

It needs [Zig](https://ziglang.org) 0.17. The dependencies, SQLite and
CRoaring, are fetched by the build.

```sh
# libfacetdb.so, libfacetdb.a and facetdb.h, in zig-out/
zig build lib -Doptimize=fast

# for another platform
zig build lib -Doptimize=fast -Dtarget=aarch64-macos
```

Making `libfacetdb.a` needs `llvm-objcopy` (from LLVM). It localizes every
symbol but `facetdb_*`.

## Tests

```sh
zig build test
```

The tests compare the engine with a simple model. They run twice: once with
the real sizes, and once with tiny pages and leaves so that small data still
exercises the code that splits them. `zig build test --fuzz -Dfuzz` runs the
same test under the fuzzer.

## License

MIT. See [LICENSE](LICENSE).

It includes [CRoaring](https://github.com/RoaringBitmap/CRoaring)
(Apache-2.0 or MIT) and [SQLite](https://www.sqlite.org/) (public domain).
