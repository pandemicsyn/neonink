import assert from 'node:assert/strict';
import { test } from 'node:test';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { COMPARISONS, PAGES, getPage } from '../src/docs-meta.mjs';
import { docJsonLd } from '../src/structured-data.mjs';
import repoDocs, { parseThemeCatalog, parseRoadmap, rewriteLinks } from './repo-docs.mjs';

test('keep decimal milestones in order and count only their own tasks', () => {
	const { milestones } = parseRoadmap([
		'## 8. Research', '- [x] Collect',
		'## 8.5. Working with agents', '### Changes', '- [ ] Group edits',
		'## 9. Writing', '- [x] Links', '- [ ] Tags',
		'## 10. Files', '- [ ] Preview PDFs',
		'## Updates', '- [x] Check for updates',
	].join('\n'));
	assert.deepEqual(milestones, [
		{ number: '8', title: 'Research', done: 1, total: 1 },
		{ number: '8.5', title: 'Working with agents', done: 0, total: 1 },
		{ number: '9', title: 'Writing', done: 1, total: 2 },
		{ number: '10', title: 'Files', done: 0, total: 1 },
	]);
});

test('rewrite real links and images while preserving Markdown examples', () => {
	const example = '[Inspect the hook](models/hook.stl)';
	const code = [
		'`' + example + '`',
		'`` a ` ' + example + ' ``',
		'```md', example, '```',
		'~~~md', example, '~~~',
		'', '    ' + example, '',
	].join('\n');
	const routes = new Map([['docs/themes.md', '/themes/'], ['docs/icon.png', '/icon.png']]);
	const link = '[![Preview](icon.png)](themes.md#dark)';
	assert.equal(rewriteLinks(code + link, 'docs/features.md', routes), code + '[![Preview](/icon.png)](/themes/#dark)');
	assert.equal(
		rewriteLinks(example, 'docs/features.md', routes),
		'[Inspect the hook](https://github.com/pandemicsyn/neonink/blob/main/docs/models/hook.stl)',
	);
});

test('blocked storage keeps the chosen mode and palette through apply', async (t) => {
	// Generate the same theme catalog as a clean Astro build.
	repoDocs().hooks['astro:config:setup']({ config: { root: new URL('../', import.meta.url) }, logger: { info() {} } });
	const theme = await import('../src/scripts/theme.ts');
	const { default: catalog } = await import('../src/data/generated/themes.json', { with: { type: 'json' } });
	const dataset = {};
	const globals = {
		window: new EventTarget(),
		document: {
			documentElement: { dataset },
			querySelector: () => null,
			querySelectorAll: () => [],
			addEventListener() {},
		},
		matchMedia: () => ({ matches: true, addEventListener() {} }),
		localStorage: {
			getItem: () => 'light',
			setItem() { throw new Error('Storage full'); },
		},
	};
	for (const [key, value] of Object.entries(globals)) {
		const original = Object.getOwnPropertyDescriptor(globalThis, key);
		Object.defineProperty(globalThis, key, { value, configurable: true });
		t.after(() => original ? Object.defineProperty(globalThis, key, original) : delete globalThis[key]);
	}
	const dark = catalog.themes.find((item) => item.appearance === 'dark' && item.id !== catalog.defaults.dark);
	theme.init();
	theme.tryTheme('dark', dark.id);
	assert.equal(dataset.theme, 'dark');
	assert.equal(dataset.dark, dark.id);
	globals.window.dispatchEvent(Object.assign(new Event('storage'), { key: 'starlight-theme' }));
	assert.equal(dataset.theme, 'light');
	assert.equal(dataset.dark, dark.id);
	globals.localStorage.getItem = () => 'dark';
	theme.setMode('dark');
	assert.equal(dataset.theme, 'dark');
	theme.setMode('auto');
	assert.equal(theme.getMode(), 'auto');
	assert.equal(dataset.theme, 'light');
	globals.localStorage.getItem = () => { throw new Error('Storage blocked'); };
	theme.setMode('dark');
	assert.equal(dataset.theme, 'dark');
	assert.equal(dataset.dark, dark.id);
	globals.window.dispatchEvent(Object.assign(new Event('storage'), { key: null }));
	assert.equal(dataset.theme, 'light');
	assert.equal(dataset.dark, catalog.defaults.dark);
});

test('read each theme independently and validate both site defaults', () => {
	const swift = readFileSync(new URL('../../Sources/NeonInkCore/ThemeCatalog.swift', import.meta.url), 'utf8');
	const themes = parseThemeCatalog(swift);
	assert.equal(themes.length, 11);
	assert.equal(themes[0].colors.accent, '#0058CC');
	assert.deepEqual(parseThemeCatalog(swift.replace('hex("#0058CC")', 'hex( "#0058CC" )')), themes);
	assert.throws(() => parseThemeCatalog(swift.replace('basePaletteID: "paper"', '$& // base')), /ThemeDefinition/);
	assert.throws(() => parseThemeCatalog(swift.replace('hex("#0058CC")', 'customAccent')), /paper.*accent/);
	assert.throws(() => parseThemeCatalog(swift.replace('id: "neon"', 'id: "neon2"')), /dark.*neon/);
	assert.throws(() => parseThemeCatalog(swift.replace(/(id: "daybreak"[^.]+)\.light/, '$1.dark')), /light.*daybreak/);
});

test('rewrite only the destination, including shared definitions', () => {
	const routes = new Map([['docs/themes.md', '/themes/']]);
	const rewrite = (text) => rewriteLinks(text, 'docs/features.md', routes);
	assert.equal(rewrite('[T](themes.md#dark "A") [T](<themes.md>)'), '[T](/themes/#dark "A") [T](</themes/>)');
	assert.equal(rewrite('[a](a(b).md)'), '[a](https://github.com/pandemicsyn/neonink/blob/main/docs/a(b).md)');
	const refs = '[One][t] [Two][t]\n\n```md\n[t]: themes.md\n```\n\n[t]: ';
	assert.equal(rewrite(refs + 'themes.md "Title"'), refs + '/themes/ "Title"');
	const external = '[G](git+https://example.org/a.git) [S](x-apple.systempreferences:com.apple.preference.security)';
	assert.equal(rewrite(external), external);
	assert.equal(rewrite('![P](../site/public/readers/neon.webp)'), '![P](/readers/neon.webp)');
	assert.equal(rewrite('![P][p]\n\n[p]: image.png'), '![P][p]\n\n[p]: https://raw.githubusercontent.com/pandemicsyn/neonink/main/docs/image.png');
});

test('sync retires only generated guides and touches the study only when needed', (t) => {
	const repo = mkdtempSync(join(tmpdir(), 'site-sync-'));
	t.after(() => rmSync(repo, { recursive: true, force: true }));
	const root = pathToFileURL(join(repo, 'site') + '/');
	for (const { source } of PAGES) {
		if (!source) continue;
		mkdirSync(dirname(join(repo, source)), { recursive: true });
		writeFileSync(join(repo, source), '# Test\n');
	}
	const catalog = 'Sources/NeonInkCore/ThemeCatalog.swift';
	mkdirSync(dirname(join(repo, catalog)), { recursive: true });
	copyFileSync(new URL('../../' + catalog, import.meta.url), join(repo, catalog));
	const study = join(repo, 'docs/reader-study.html');
	const target = new URL('public/research/reader-study.html', root);
	const sync = () => repoDocs().hooks['astro:config:setup']({ config: { root }, logger: { info() {} } });
	writeFileSync(study, 'first');
	sync();
	const css = readFileSync(new URL('src/styles/generated/palettes.css', root), 'utf8');
	const [screen, print] = css.split('@media print');
	assert.match(screen, /@media not print[\s\S]*data-dark='neon'/);
	assert.match(print, /:root \{[\s\S]*color-scheme: light;/);
	assert.doesNotMatch(print, /color-scheme: dark/);
	const retired = new URL('src/content/docs/guides/retired.md', root);
	const neighbor = new URL('src/content/docs/guides/neighbor.md', root);
	copyFileSync(new URL('src/content/docs/docs.md', root), retired);
	writeFileSync(neighbor, '# Original');
	utimesSync(target, 1, 1);
	sync();
	assert.equal(statSync(target).mtimeMs, 1000);
	assert.equal(existsSync(retired), false);
	assert.equal(readFileSync(neighbor, 'utf8'), '# Original');
	writeFileSync(study, 'second');
	sync();
	assert.equal(readFileSync(target, 'utf8'), 'second');
	rmSync(target);
	sync();
	assert.equal(readFileSync(target, 'utf8'), 'second');

	const conflict = new URL('src/content/docs/guides/review.md', root);
	writeFileSync(conflict, '# Keep this draft');
	assert.throws(sync, /Refusing to overwrite/);
	assert.equal(readFileSync(conflict, 'utf8'), '# Keep this draft');
});

test('every published guide has one source and the same nested route in release notes', () => {
	const sources = PAGES.flatMap(({ source }) => source ? [source] : []);
	assert.equal(new Set(sources).size, sources.length);
	assert.equal(new Set(PAGES.map((page) => page.route)).size, PAGES.length);
	for (const { source, route } of PAGES) {
		if (!source) continue;
		assert.match(readFileSync(new URL('../../' + source, import.meta.url), 'utf8'), /^# .+/);
		if (route.includes('/')) assert.equal(source, 'docs/' + route + '.md');
	}
});

test('comparisons and how-to guides link to each other and have distinct search metadata', () => {
	for (const comparison of COMPARISONS.pages) {
		const guide = getPage(comparison.guide);
		assert.notEqual(comparison.description, guide.description);
		for (const [from, to] of [[guide, comparison], [comparison, guide]]) {
			const markdown = readFileSync(new URL('../../' + from.source, import.meta.url), 'utf8');
			const rewritten = rewriteLinks(markdown, from.source, new Map([[to.source, to.href]]));
			assert.ok(rewritten.includes('](' + to.href + ')'), from.route + ' should link to ' + to.route);
		}
	}
});

test('structured data follows the visible guide, comparison and developer hierarchy', () => {
	for (const [route, type, trail] of [
		['docs', 'CollectionPage', ['/']],
		['guides/review', 'TechArticle', ['/', '/docs/', '/guides/']],
		['compare/bear', 'Article', ['/', '/compare/']],
		['developers/tools', 'TechArticle', ['/', '/developers/']],
	]) {
		const page = getPage(route);
		const [article, breadcrumb] = docJsonLd(page)['@graph'];
		assert.equal(article['@type'], type);
		assert.equal(article.url, 'https://neonink.app' + page.href);
		assert.equal(article.headline ?? article.name, page.title);
		assert.equal(breadcrumb['@type'], 'BreadcrumbList');
		assert.deepEqual(breadcrumb.itemListElement.map((item) => new URL(item.item).pathname), [...trail, page.href]);
	}
});
