#!/usr/bin/env node
// Dumps the already-tagged documents from the tags project's sqlite database
// as lines for `zig build import`:
//
//   <internal_id>\t<facet>:<value>\t<facet>:<value>...\n
//
//   node scripts/off/export.mjs ../tags/off.sqlite | zig build import -Doptimize=ReleaseFast -- off-db
//
// The tagging rules live in ../tags/scripts/off (import.mjs + taxonomy.mjs);
// re-run that to change what products are tagged with, then re-export.

import { DatabaseSync } from 'node:sqlite';

const path = process.argv[2];
if (!path) {
	console.error('usage: export.mjs <off.sqlite> [--limit n]');
	process.exit(1);
}
const li = process.argv.indexOf('--limit');
const limit = li > 0 ? parseInt(process.argv[li + 1], 10) : -1;

const db = new DatabaseSync(path, { readOnly: true });
const rows = db.prepare('select internal_id, tags from documents order by internal_id limit ?').iterate(limit);

const out = [];
let buffered = 0;
const flush = () => new Promise((resolve) => {
	if (out.length === 0) return resolve();
	const ok = process.stdout.write(out.join(''));
	out.length = 0;
	buffered = 0;
	ok ? resolve() : process.stdout.once('drain', resolve);
});

let count = 0;
let skipped = 0;
for (const { internal_id, tags } of rows) {
	// Writer.zig format: each tag is a u16le length + bytes
	const buf = Buffer.from(tags);
	const parts = [String(internal_id)];
	for (let off = 0; off < buf.length;) {
		const len = buf.readUInt16LE(off);
		const tag = buf.toString('utf8', off + 2, off + 2 + len);
		off += 2 + len;
		if (tag.indexOf(':') < 1 || /[\t\n]/.test(tag)) { skipped++; continue; }
		parts.push(tag);
	}
	const line = parts.join('\t') + '\n';
	out.push(line);
	buffered += line.length;
	count++;
	if (buffered > 1 << 20) await flush();
}
await flush();
db.close();
console.error(`exported ${count} documents (${skipped} malformed tags skipped)`);
