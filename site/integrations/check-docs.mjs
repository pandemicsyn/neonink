// Validate the rendered HTML, including Starlight's final heading IDs and the
// links produced by Astro components. Run after the archive and sitemap exist.
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { parse, walkSync, ELEMENT_NODE } from 'ultrahtml';
import { PAGES } from '../src/docs-meta.mjs';
import { site } from '../src/social.mjs';

const dist = new URL('../dist/', import.meta.url);
const read = (path) => readFileSync(new URL(path, dist), 'utf8');
const redirects = new Set(read('_redirects').split('\n').map((line) => line.split(/\s+/)[0]));
const sitemap = read('sitemap-0.xml');
const index = read('llms.txt');
const titles = new Set();
const pages = new Map();

for (const path of ['/', ...PAGES.map((page) => page.href)]) {
	const url = site + path;
	const html = parse(read(path.slice(1) + 'index.html'));
	const ids = new Set();
	const links = [];
	const canonical = [];
	const title = [];
	let headings = 0;
	walkSync(html, (node) => {
		if (node.type !== ELEMENT_NODE) return;
		const { id, href, src, rel } = node.attributes;
		if (id) {
			assert(!ids.has(id), `Duplicate ID ${path}#${id}`);
			ids.add(id);
		}
		if (node.name === 'h1') headings++;
		if (node.name === 'title') title.push(node.children[0]?.value);
		if (node.name === 'link' && rel === 'canonical') canonical.push(href);
		if (node.name === 'a' && href) links.push(href);
		if (src) links.push(src);
	});
	assert.equal(headings, 1, `Expected one H1 on ${path}`);
	assert(title.length === 1 && title[0] && !titles.has(title[0]), `Missing or duplicate title on ${path}`);
	titles.add(title[0]);
	assert.deepEqual(canonical, [url], `Wrong canonical URL on ${path}`);
	assert(sitemap.includes(`<loc>${url}</loc>`), `Missing from sitemap: ${path}`);
	assert(index.includes(`](${url})`), `Missing from llms.txt: ${path}`);
	pages.set(path, { ids, links });
}

// Follow links from the homepage. A sitemap entry alone doesn't make a guide reachable.
const reachable = new Set(['/']);
for (const path of reachable) {
	for (const href of pages.get(path).links) {
		const { origin, pathname, hash } = new URL(href, site + path);
		if (origin !== site || redirects.has(pathname)) continue;
		const target = pages.get(pathname);
		if (target) {
			reachable.add(pathname);
			if (hash) assert(target.ids.has(decodeURIComponent(hash.slice(1))), `Broken anchor on ${path}: ${href}`);
		} else {
			const file = new URL(pathname.slice(1), dist);
			const asset = pathname.endsWith('/') ? new URL('index.html', file) : file;
			assert(existsSync(asset) || existsSync(new URL(file.href + '.html')), `Broken link on ${path}: ${href}`);
		}
	}
}
for (const path of pages.keys()) assert(reachable.has(path), `No link from the site to ${path}`);
console.log(`Checked links, headings and indexing for ${pages.size} public pages.`);
