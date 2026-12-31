import assert from 'node:assert/strict';
import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import sharp from 'sharp';
import { parseThemeCatalog } from './repo-docs.mjs';

test('each theme selects its own full-size journal preview', async () => {
	const page = readFileSync(new URL('../src/pages/index.astro', import.meta.url), 'utf8');
	const swift = readFileSync(new URL('../../Sources/NeonInkCore/ThemeCatalog.swift', import.meta.url), 'utf8');
	const images = new Set();
	const themes = parseThemeCatalog(swift);
	for (const { id, appearance } of themes) {
		const url = `/readers/${id}.webp`;
		const selector = id === 'daybreak' ? "[data-theme='light']" : `[data-theme='${appearance}'][data-${appearance}='${id}']`;
		assert.ok(page.includes(id === 'neon' ? `var(--preview, url('${url}'))` : `${selector}) .reader { --preview: url('${url}')`), id);
		const bytes = readFileSync(new URL('../public' + url, import.meta.url));
		const { format, width, height } = await sharp(bytes).metadata();
		assert.deepEqual([format, width, height], ['webp', 1920, 1239], id);
		images.add(hash('sha256', bytes));
	}
	assert.equal(images.size, themes.length);
});

test('narrow previews frame the journal inside the reading pane', () => {
	const page = readFileSync(new URL('../src/pages/index.astro', import.meta.url), 'utf8');
	const crop = page.match(/@media \(max-width: 40rem\)\s*\{\s*\.reader\s*\{([^}]+)\}/)?.[1];
	assert.ok(crop, 'expected a mobile crop');
	const [, ratio] = crop.match(/aspect-ratio:\s*1\s*\/\s*([\d.]+)/);
	const [, size] = crop.match(/background-size:\s*([\d.]+)% auto/);
	const [, x, y] = crop.match(/background-position:\s*([\d.]+)% ([\d.]+)%/);
	// CSS positions are fractions of the space left over after sizing the image.
	const width = 1920 * 100 / size;
	const height = width * ratio;
	const left = (1920 - width) * x / 100;
	const top = (1239 - height) * y / 100;
	assert.ok(left >= 776, 'exclude the note list');
	assert.ok(left <= 815 && left + width >= 1815, 'include the fold chevron and full table');
	assert.ok(top >= 141 && top <= 200, 'include the title without the toolbar');
	assert.ok(top + height <= 1200, 'exclude the status bar');
});
