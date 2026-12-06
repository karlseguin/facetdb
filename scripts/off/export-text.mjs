#!/usr/bin/env node
// Like export.mjs, with each product's name, brand and description as text
// facets (title, brand_name and description, see src/cmd/off.zig):
//
//   <internal_id>\t<facet>:<value>\t...\n
//
//   node scripts/off/export-text.mjs ~/code/karl/tags/off.sqlite | zig build import -Doptimize=ReleaseFast -- off-text-db --text

import { DatabaseSync } from 'node:sqlite';

const path = process.argv[2];
if (!path) {
	console.error('usage: export-text.mjs <off.sqlite>');
	process.exit(1);
}

const db = new DatabaseSync(path, { readOnly: true });
const rows = db.prepare('select internal_id, payload, tags from documents order by internal_id').iterate();
const clean = (s) => (s ?? '').replace(/[\t\n\r]+/g, ' ').trim();

const out = [];
let count = 0;
let buffered = 0;
const flush = () => new Promise((resolve) => {
	if (out.length === 0) return resolve();
	const ok = process.stdout.write(out.join(''));
	out.length = 0;
	buffered = 0;
	ok ? resolve() : process.stdout.once('drain', resolve);
});

for (const { internal_id, payload, tags } of rows) {
	const p = JSON.parse(Buffer.from(payload).toString('utf8'));
	const parts = [String(internal_id)];
	for (const [facet, value] of [['title', p.name], ['brand_name', p.brand], ['description', p.description]]) {
		const text = clean(value);
		if (text) parts.push(`${facet}:${text}`);
	}
	const buf = Buffer.from(tags);
	for (let off = 0; off < buf.length;) {
		const len = buf.readUInt16LE(off);
		const tag = buf.toString('utf8', off + 2, off + 2 + len);
		off += 2 + len;
		if (tag.indexOf(':') > 0 && !/[\t\n]/.test(tag)) parts.push(tag);
	}
	const line = parts.join('\t') + '\n';
	out.push(line);
	buffered += line.length;
	count++;
	if (buffered > 1 << 20) await flush();
}
await flush();
console.error(`exported ${count} documents`);
