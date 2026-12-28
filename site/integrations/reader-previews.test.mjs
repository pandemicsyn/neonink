import assert from 'node:assert/strict';
import { hash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import sharp from 'sharp';
import interfaceAudit from './interface-audit.mjs';
import { parseThemeCatalog } from './repo-docs.mjs';

test('each theme selects its own full-size journal preview', async (t) => {
	const dir = mkdtempSync(join(tmpdir(), 'readers-'));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const publicDir = pathToFileURL(dir + '/');
	interfaceAudit().hooks['astro:config:setup']({ config: { publicDir } });

	const page = readFileSync(new URL('../src/pages/index.astro', import.meta.url), 'utf8');
	const swift = readFileSync(new URL('../../Sources/NeonInkCore/ThemeCatalog.swift', import.meta.url), 'utf8');
	const images = new Set();
	const themes = parseThemeCatalog(swift);
	for (const { id, appearance } of themes) {
		const url = `/readers/${id}.webp`;
		const selector = id === 'daybreak' ? "[data-theme='light']" : `[data-theme='${appearance}'][data-${appearance}='${id}']`;
		assert.ok(page.includes(id === 'neon' ? `var(--preview, url('${url}'))` : `${selector}) .reader { --preview: url('${url}')`), id);
		const file = ['aurora', 'porcelain', 'silver'].includes(id)
			? new URL(url.slice(1), publicDir)
			: new URL('../public' + url, import.meta.url);
		const bytes = readFileSync(file);
		const { format, width, height } = await sharp(bytes).metadata();
		assert.deepEqual([format, width, height], ['webp', 1920, 1239], id);
		images.add(hash('sha256', bytes));
	}
	assert.equal(images.size, themes.length);
});

test('narrow previews frame the journal inside the newer reading pane', () => {
	const page = readFileSync(new URL('../src/pages/index.astro', import.meta.url), 'utf8');
	const mobile = page.match(/@media \(max-width: 40rem\)\s*\{\s*\.reader\s*\{([^}]+)\}([^{}]+)\{([^}]+)\}/);
	assert.ok(mobile, 'expected a separate mobile crop for the newer captures');
	const [, defaults, selectors, crop] = mobile;
	assert.deepEqual(selectors.split(',').map((s) => s.trim()).sort(), [
		":global(:root[data-theme='dark'][data-dark='aurora']) .reader",
		":global(:root[data-theme='dark'][data-dark='silver']) .reader",
		":global(:root[data-theme='light'][data-light='porcelain']) .reader",
	]);
	const [, ratio] = defaults.match(/aspect-ratio:\s*1\s*\/\s*([\d.]+)/);
	const [, size] = crop.match(/background-size:\s*([\d.]+)% auto/);
	const [, x, y] = crop.match(/background-position:\s*([\d.]+)% ([\d.]+)%/);
	// CSS positions are fractions of the space left over after sizing the image.
	const width = 1920 * 100 / size;
	const height = width * ratio;
	const left = (1920 - width) * x / 100;
	const top = (1239 - height) * y / 100;
	assert.ok(left >= 764 && left + width <= 1484, 'exclude both adjacent panes');
	assert.ok(left <= 790 && left + width >= 1443, 'include the fold chevron and full photo');
	assert.ok(top <= 156 && top + height >= 1104, 'include the title and last line');
});
