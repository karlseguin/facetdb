#!/usr/bin/env node
// Streams the OpenFoodFacts JSONL dump, tags each product and writes lines for
// `zig build import`:
//
//   <id>\t<facet>:<value>\t<facet>:<value>...\n
//
//   node scripts/off/export.mjs ~/code/karl/openfoodfacts-products.jsonl | zig build import -Doptimize=ReleaseFast -- off-db
//   node scripts/off/export.mjs ~/code/karl/openfoodfacts-products.jsonl --text | zig build import -Doptimize=ReleaseFast -- off-text-db --text
//
// Options:
//   --limit <n>   stop after n products
//   --text        also emit the product's name, brand and description as the
//                 text facets title, brand_name and description (src/cmd/off.zig)
//
// Ids are assigned 1, 2, 3... in file order, skipping rejected products and
// duplicate codes, so the same dump always gives the same ids. Tags are leaf
// paths only ("category:pantry/soup", not also "category:pantry"): the engine's
// hierarchy_sep adds the ancestors. The rules live in taxonomy.mjs. A summary
// goes to stderr.

import fs from 'node:fs';
import readline from 'node:readline';
import { parseArgs } from 'node:util';
import * as T from './taxonomy.mjs';

const { values: args, positionals } = parseArgs({
	allowPositionals: true,
	options: {
		limit: { type: 'string' },
		text: { type: 'boolean', default: false },
	},
});
if (positionals.length !== 1) {
	console.error('usage: export.mjs <openfoodfacts-products.jsonl> [--limit n] [--text]');
	process.exit(1);
}
const INPUT = positionals[0];
const LIMIT = args.limit ? parseInt(args.limit, 10) : Infinity;

// ---------------------------------------------------------------------------
// precomputed lookups from taxonomy
// ---------------------------------------------------------------------------
const firstMatch = (rows) => {
	const index = new Map(); // off tag -> row position
	rows.forEach(([, ...offTags], i) => offTags.forEach((t) => { if (!index.has(t)) index.set(t, i); }));
	return (offTags) => {
		let best = Infinity;
		for (const t of offTags) {
			const i = index.get(t);
			if (i !== undefined && i < best) best = i;
		}
		return best === Infinity ? null : rows[best][0];
	};
};
const aisleFor = firstMatch(T.AISLES);
const labelGroups = T.LABELS.map(firstMatch);
const OCCASION_INDEX = new Map(T.OCCASIONS.flatMap(([path, ...offTags]) => offTags.map((t) => [t, path])));

// node attribute lookup with prefix inheritance
const nodeAttrs = new Map();
const attrsFor = (path) => {
	let cached = nodeAttrs.get(path);
	if (cached) return cached;
	const parts = path.split('/');
	cached = {};
	for (let i = 1; i <= parts.length; i++) {
		Object.assign(cached, T.NODES[parts.slice(0, i).join('/')]);
	}
	nodeAttrs.set(path, cached);
	return cached;
};

const singular = (w) => w.replace(/(ies)$/, 'y').replace(/(oes|ches|shes)$/, (m) => m.slice(0, -2)).replace(/s$/, '');
const ING_WORDS = new Map(); // word -> "group/name"
for (const [group, name, ...extra] of T.INGREDIENTS) {
	for (const w of [name, ...extra]) ING_WORDS.set(w, `${group}/${name}`);
}
const ING_ID_EXCLUDE = new Set(T.INGREDIENT_ID_EXCLUDE);
// one regex over the product name for all ingredient words (incl. plurals)
const NAME_RE = new RegExp(
	`\\b(${[...ING_WORDS.keys()].sort((a, b) => b.length - a.length).map((w) => w.replace('-', '[ -]')).join('|')})(?:e?s)?\\b`,
	'gi',
);

const COUNTRY_ALIASES = { usa: 'united-states', 'the-usa': 'united-states', us: 'united-states', uk: 'united-kingdom', 'great-britain': 'united-kingdom', england: 'united-kingdom', scotland: 'united-kingdom', wales: 'united-kingdom', holland: 'netherlands' };

// ---------------------------------------------------------------------------
// product -> tags
// ---------------------------------------------------------------------------
function englishName(o) {
	const name = o.product_name_en || (o.lang === 'en' ? o.product_name : null);
	if (typeof name !== 'string') return null;
	let clean = name.replace(/\s+/g, ' ').trim();
	// a lot of "English" names are actually untranslated; require mostly-latin text
	if (/[^\x00-ɏ‘-‟™]/.test(clean)) return null;
	// US data often looks like "Harris teeter, diced tomatoes": drop the brand prefix
	const comma = clean.indexOf(', ');
	if (comma > 0 && typeof o.brands === 'string') {
		const norm = (s) => s.toLowerCase().replace(/[^a-z0-9]/g, '');
		const head = norm(clean.slice(0, comma));
		if (head && o.brands.split(',').some((b) => norm(b).startsWith(head) || head.startsWith(norm(b) || '\0'))) {
			clean = clean.slice(comma + 2);
		}
	}
	if (clean.length < 3 || clean.length > 150) return null;
	return clean[0].toUpperCase() + clean.slice(1);
}

function ingredientTags(o, name, out) {
	const found = new Set();
	for (const m of name.matchAll(NAME_RE)) {
		const w = m[1].toLowerCase().replace(' ', '-');
		const hit = ING_WORDS.get(w);
		if (hit) found.add(hit);
	}
	const consider = (ing, first) => {
		if (!ing?.id || !(first || ing.percent_estimate >= T.MAJOR_PERCENT)) return;
		const words = ing.id.replace(/^[a-z]{2}:/, '').split('-');
		if (words.some((w) => ING_ID_EXCLUDE.has(w))) return;
		for (let i = 0; i < words.length; i++) {
			// try two-word names first (sweet-potato), then single words
			const hit = ING_WORDS.get(`${words[i]}-${singular(words[i + 1] ?? '')}`) ?? ING_WORDS.get(singular(words[i]));
			if (hit) { found.add(hit); return; }
		}
	};
	(o.ingredients ?? []).slice(0, 4).forEach((ing, i) => consider(ing, i === 0));
	for (const f of found) out.push(`ingredient:${f}`);
}

function originTags(o, out) {
	const add = (slug) => {
		slug = COUNTRY_ALIASES[slug] ?? slug;
		if (T.COUNTRIES[slug]) out.push(`origin:${T.COUNTRIES[slug]}`);
	};
	for (const t of o.origins_tags ?? []) {
		if (T.REGIONS[t]) out.push(`origin:${T.REGIONS[t]}`);
		else if (t.startsWith('en:')) add(t.slice(3));
	}
	for (const t of o.labels_tags ?? []) {
		const m = /^en:(?:made-in|product-of|produced-in)-(.+)$/.exec(t);
		if (m) add(m[1]);
	}
}

function brandTag(o) {
	const t = (o.brands_tags ?? []).find((b) => typeof b === 'string' && b.length > 1);
	if (!t) return null;
	const slug = t.replace(/^[a-z]{2}:/, '');
	return slug.length > 1 && slug.length < 60 ? slug : null;
}

function productTags(o, name, aisle) {
	const tags = [`category:${aisle}`];
	const attrs = attrsFor(aisle);
	const cats = o.categories_tags;
	const labels = o.labels_tags ?? [];
	const analysis = o.ingredients_analysis_tags ?? [];

	const brand = brandTag(o);
	if (brand) tags.push(`brand:${brand}`);

	// storage: aisle default, but a frozen OFF category always wins
	const storage = cats.includes('en:frozen-foods') ? 'frozen' : attrs.storage;
	if (storage) tags.push(`storage:${storage}`);
	if (attrs.prep) tags.push(`prep:${attrs.prep}`);

	// diet. vegan is a child of vegetarian.
	const has = (list) => list.some((l) => labels.includes(l));
	const blocks = attrs.blocks;
	const vegan = blocks == null && (has(T.DIET_LABELS.vegan) || analysis.includes('en:vegan'));
	const vegetarian = blocks !== 'vegetarian' && (vegan || has(T.DIET_LABELS.vegetarian) || analysis.includes('en:vegetarian'));
	if (vegan) tags.push('diet:vegetarian/vegan');
	else if (vegetarian) tags.push('diet:vegetarian');
	const allergens = o.allergens_tags ?? [];
	if (has(T.DIET_LABELS['gluten-free']) || cats.includes('en:products-without-gluten')) {
		if (!allergens.includes('en:gluten')) tags.push('diet:gluten-free');
	}
	if (has(T.DIET_LABELS['lactose-free'])) tags.push('diet:lactose-free');
	if (labels.some((l) => l.startsWith('en:kosher') || l.endsWith('-kosher'))) tags.push('diet:kosher');
	if (labels.some((l) => l.startsWith('en:halal'))) tags.push('diet:halal');

	for (const group of labelGroups) {
		const l = group(labels);
		if (l) tags.push(`label:${l}`);
	}

	for (const a of allergens) {
		if (T.ALLERGENS[a]) tags.push(`contains:${T.ALLERGENS[a]}`);
	}

	let packaged = false;
	for (const s of o.packaging_shapes_tags ?? []) {
		if (T.PACKAGING[s]) { tags.push(`packaging:${T.PACKAGING[s]}`); packaged = true; }
	}
	// OFF's en:canned-foods also covers jars, but jarred goods are rarely
	// filed there; good enough to fill the gap when shapes are missing
	if (!packaged && cats.includes('en:canned-foods')) tags.push('packaging:can');

	for (const c of cats) {
		const occ = OCCASION_INDEX.get(c);
		if (occ) tags.push(`occasion:${occ}`);
	}

	const grade = o.nutriscore_grade;
	if (typeof grade === 'string' && /^[a-e]$/.test(grade)) tags.push(`nutri-score:${grade}`);
	if (T.NOVA[o.nova_group]) tags.push(`processing:${T.NOVA[o.nova_group]}`);

	ingredientTags(o, name, tags);
	originTags(o, tags);
	return tags;
}

// prune redundant tags: "occasion:snack" when "occasion:snack/sweet" exists
function pruneParents(tags) {
	const set = new Set(tags);
	return [...set].filter((t) => ![...set].some((o) => o !== t && o.startsWith(t + '/')));
}

// The import line format can't carry tabs or newlines, and a facet needs a
// name. Byte-sorted so that the output is stable.
function cleanTags(tags) {
	return tags
		.filter((t) => t.indexOf(':') > 0 && !/[\t\n]/.test(t) && Buffer.byteLength(t) <= 1024)
		.map((t) => Buffer.from(t, 'utf8'))
		.sort(Buffer.compare)
		.map((b) => b.toString('utf8'));
}

const clean = (s) => (typeof s === 'string' ? s.replace(/[\t\n\r]+/g, ' ').trim() : '');

// ---------------------------------------------------------------------------
// main loop
// ---------------------------------------------------------------------------
const out = [];
let buffered = 0;
const flush = () => new Promise((resolve) => {
	if (out.length === 0) return resolve();
	const ok = process.stdout.write(out.join(''));
	out.length = 0;
	buffered = 0;
	ok ? resolve() : process.stdout.once('drain', resolve);
});

const stats = { lines: 0, skipped: {}, exported: 0, duplicates: 0 };
const skip = (why) => { stats.skipped[why] = (stats.skipped[why] ?? 0) + 1; };
const tagCounts = new Map();
const facetCounts = new Map(); // facet -> products with at least one tag in it
const unmatched = new Map();
const seen = new Set(); // product codes, the first one wins
const totalBytes = fs.statSync(INPUT).size;
const input = fs.createReadStream(INPUT, { highWaterMark: 4 << 20 });
const started = Date.now();

const lines = readline.createInterface({ input, crlfDelay: Infinity });
for await (const line of lines) {
	stats.lines++;
	if (stats.lines % 100_000 === 0) {
		const pct = ((input.bytesRead / totalBytes) * 100).toFixed(1);
		const secs = ((Date.now() - started) / 1000).toFixed(0);
		process.stderr.write(`\r${pct}%  ${secs}s  lines=${stats.lines}  exported=${stats.exported}   `);
	}

	// cheap pre-filters before paying for JSON.parse on ~19KB lines
	if (!line.includes('"categories_tags":["')) { skip('no_category'); continue; }
	if (!line.includes('"product_name_en":"') && !line.includes('"lang":"en"')) { skip('not_english'); continue; }

	let o;
	try { o = JSON.parse(line); } catch { skip('bad_json'); continue; }

	if (o.product_type && o.product_type !== 'food') { skip('not_food'); continue; }
	const code = o.code;
	if (typeof code !== 'string' || !/^\d{6,14}$/.test(code)) { skip('bad_code'); continue; }
	const name = englishName(o);
	if (!name) { skip('not_english'); continue; }
	if (!brandTag(o)) { skip('no_brand'); continue; }
	if (!Array.isArray(o.categories_tags) || o.categories_tags.length === 0) { skip('no_category'); continue; }

	const aisle = aisleFor(o.categories_tags);
	if (!aisle) {
		skip('no_aisle');
		const leaf = o.categories_tags.filter((c) => c.startsWith('en:')).at(-1) ?? o.categories_tags.at(-1);
		unmatched.set(leaf, (unmatched.get(leaf) ?? 0) + 1);
		continue;
	}

	if (seen.has(code)) { stats.duplicates++; continue; }
	seen.add(code);

	const tags = cleanTags(pruneParents(productTags(o, name, aisle)));
	stats.exported++;
	const parts = [String(stats.exported)];
	if (args.text) {
		const desc = o.generic_name_en || (o.lang === 'en' ? o.generic_name : null);
		const brand = typeof o.brands === 'string' ? o.brands.split(',')[0] : null;
		for (const [facet, value] of [['title', name], ['brand_name', brand], ['description', desc]]) {
			const text = clean(value);
			if (text) parts.push(`${facet}:${text}`);
		}
	}
	parts.push(...tags);
	const out_line = parts.join('\t') + '\n';
	out.push(out_line);
	buffered += out_line.length;
	if (buffered > 1 << 20) await flush();

	for (const t of tags) tagCounts.set(t, (tagCounts.get(t) ?? 0) + 1);
	for (const f of new Set(tags.map((t) => t.slice(0, t.indexOf(':'))))) facetCounts.set(f, (facetCounts.get(f) ?? 0) + 1);
	if (stats.exported >= LIMIT) break;
}
await flush();
lines.close();
input.destroy();

// ---------------------------------------------------------------------------
// summary, to stderr since stdout is the import stream
// ---------------------------------------------------------------------------
const log = (...a) => console.error(...a);
const byFacet = {};
for (const [t, n] of tagCounts) {
	const facet = t.slice(0, t.indexOf(':'));
	(byFacet[facet] ??= { products: facetCounts.get(facet), distinct: 0, top: [] });
	byFacet[facet].distinct++;
	byFacet[facet].top.push([t, n]);
}
const products = stats.exported || 1;
process.stderr.write('\n');
log(`exported ${stats.exported} products in ${((Date.now() - started) / 1000).toFixed(0)}s (${stats.lines} lines, ${stats.duplicates} duplicate codes)`);
log('skipped:', stats.skipped);
log('\nfacet          coverage  distinct  top');
for (const [facet, f] of Object.entries(byFacet).sort((a, b) => b[1].products - a[1].products)) {
	f.top.sort((a, b) => b[1] - a[1]);
	const top = f.top.slice(0, 4).map(([t, n]) => `${t.slice(facet.length + 1)} (${n})`).join(', ');
	log(`${facet.padEnd(14)} ${((f.products / products) * 100).toFixed(0).padStart(7)}%  ${String(f.distinct).padStart(8)}  ${top}`);
}
const topUnmatched = [...unmatched].sort((a, b) => b[1] - a[1]).slice(0, 25);
log('\nmost common categories with no aisle (add them to AISLES in taxonomy.mjs):');
log(topUnmatched.map(([c, n]) => `${n} ${c}`).join(', '));
