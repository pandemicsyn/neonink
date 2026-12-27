import assert from 'node:assert/strict';
import { test } from 'node:test';
import repoDocs, { parseRoadmap, rewriteLinks } from './repo-docs.mjs';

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
	assert.match(rewriteLinks(example, 'docs/features.md', routes), /github\.com\/.*\/docs\/models\/hook\.stl\)/);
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
			dispatchEvent() {},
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
