// @ts-check
/**
 * Publishes the repository's product docs on the site.
 *
 * ROADMAP.md and the Markdown files in docs/ stay the single source of truth. On every
 * `astro dev` and `astro build`, this integration copies them into Starlight's
 * content folder with frontmatter, rewrites repo-relative links to site routes,
 * copies the interactive reader study into `public/`, writes a roadmap summary
 * that the landing page uses for milestone progress, and turns the app's
 * built-in themes (Sources/NeonInkCore/ThemeCatalog.swift) into site palettes.
 *
 * Generated files are listed in site/.gitignore. Edit the originals instead.
 */
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, join, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { fromMarkdown } from 'mdast-util-from-markdown';
import { visit } from 'unist-util-visit';
import { BRANCH, PAGES, REPO_URL, readReleaseVersion } from '../src/docs-meta.mjs';
import { docJsonLd, serializeJsonLd } from '../src/structured-data.mjs';

/** Non-Markdown repo files the site serves directly. Keys are repo paths. */
const ASSETS = {
	'docs/reader-study.html': 'research/reader-study.html',
};

/** The app's theme catalog: the site offers exactly the palettes the app ships. */
const THEME_CATALOG = 'Sources/NeonInkCore/ThemeCatalog.swift';

/** The site opens in the Daybreak + Neon pair; visitors can pick any shipped theme. */
const SITE_DEFAULTS = { light: 'daybreak', dark: 'neon' };

/**
 * @param {string} siteRoot absolute path of the Astro project
 */
function sync(siteRoot) {
	const repoRoot = resolve(siteRoot, '..');
	const contentDir = join(siteRoot, 'src/content/docs');
	const publicDir = join(siteRoot, 'public');
	const dataDir = join(siteRoot, 'src/data/generated');
	mkdirSync(contentDir, { recursive: true });
	mkdirSync(dataDir, { recursive: true });

	const themes = parseThemeCatalog(readFileSync(join(repoRoot, THEME_CATALOG), 'utf8'));

	/** @type {Map<string, string>} repo path → site URL */
	const routes = new Map();
	for (const { source, href } of PAGES) {
		if (source) routes.set(source, href);
	}
	// Workers static assets serve /x.html at /x, so link to the clean URL.
	for (const [from, to] of Object.entries(ASSETS)) routes.set(from, `/${to.replace(/\.html$/, '')}`);

	const current = new Set();
	for (const page of PAGES) {
		const { source, route, title, description } = page;
		const markdown = source ? readFileSync(join(repoRoot, source), 'utf8') : '';
		const body = source ? rewriteLinks(stripTitle(markdown), source, routes) : '';
		const lastUpdated = source ? gitDate(repoRoot, source) : null;
		const jsonLd = serializeJsonLd(docJsonLd({ route, title, description, lastUpdated }));
		const frontmatter = [
			'---',
			`title: ${JSON.stringify(title)}`,
			`description: ${JSON.stringify(description)}`,
			'template: splash',
			'head:',
			title.includes('Neon Ink') ? '  - tag: title' : null,
			title.includes('Neon Ink') ? `    content: ${JSON.stringify(title)}` : null,
			'  - tag: script',
			'    attrs:',
			'      type: application/ld+json',
			`    content: ${JSON.stringify(jsonLd)}`,
			'---',
			`<!-- Generated from ${source ?? 'site/src/docs-meta.mjs'} by site/integrations/repo-docs.mjs. Edit the original. -->`,
		].filter(Boolean).join('\n');
		const path = join(contentDir, `${route}.md`);
		current.add(path);
		mkdirSync(dirname(path), { recursive: true });
		if (existsSync(path) && !isGenerated(path)) throw new Error(`Refusing to overwrite ${path}`);
		writeIfChanged(path, `${frontmatter}\n\n${body}`);
	}

	// Preserve hand-written neighbors when switching branches or retiring a guide.
	for (const entry of readdirSync(contentDir, { withFileTypes: true, recursive: true })) {
		if (!entry.isFile() || !entry.name.endsWith('.md')) continue;
		const path = join(entry.parentPath, entry.name);
		if (!current.has(path) && isGenerated(path)) unlinkSync(path);
	}

	for (const [from, to] of Object.entries(ASSETS)) {
		const target = join(publicDir, to);
		mkdirSync(dirname(target), { recursive: true });
		writeIfChanged(target, readFileSync(join(repoRoot, from), 'utf8'));
	}

	const roadmap = parseRoadmap(readFileSync(join(repoRoot, 'ROADMAP.md'), 'utf8'));
	writeIfChanged(join(dataDir, 'roadmap.json'), `${JSON.stringify(roadmap, null, '\t')}\n`);

	const version = readReleaseVersion(siteRoot);
	writeIfChanged(join(dataDir, 'release.json'), `${JSON.stringify({ version }, null, '\t')}\n`);

	writeIfChanged(join(dataDir, 'themes.json'), `${JSON.stringify({ defaults: SITE_DEFAULTS, themes }, null, '\t')}\n`);
	const stylesDir = join(siteRoot, 'src/styles/generated');
	mkdirSync(stylesDir, { recursive: true });
	writeIfChanged(join(stylesDir, 'palettes.css'), paletteCss(themes));
}

/**
 * Reads the built-in themes and their palettes out of ThemeCatalog.swift.
 * Fails the build if the file's shape changes, rather than shipping stale colors.
 * @param {string} swift
 */
export function parseThemeCatalog(swift) {
	/** @param {string} why */
	const fail = (why) => {
		throw new Error(`Could not read themes from ${THEME_CATALOG}: ${why}`);
	};

	const definitions = [
		...swift.matchAll(
			/ThemeDefinition\(\s*id:\s*"([^"]+)",\s*name:\s*"([^"]+)",\s*appearance:\s*\.(light|dark),[^()]*basePaletteID:\s*"([^"]+)"\s*\)/g,
		),
	].map(([, id, name, appearance, paletteId]) => ({ id, name, appearance, paletteId }));
	if (definitions.length === 0) fail('found no ThemeDefinition entries');

	if (definitions.length !== swift.match(/ThemeDefinition\s*\(/g)?.length) fail('unsupported ThemeDefinition format');
	for (const [appearance, id] of Object.entries(SITE_DEFAULTS)) {
		if (!definitions.some((theme) => theme.id === id && theme.appearance === appearance)) {
			fail(`missing ${appearance} default "${id}"`);
		}
	}

	/** palette id → Swift constant name, from the builtInPalettes dictionary */
	const paletteConstants = new Map(
		[...swift.matchAll(/^\s*"([a-z0-9-]+)":\s*(\w+Colors),?\s*$/gm)].map(([, id, constant]) => [id, constant]),
	);

	/** Swift constant name → { description, colors } */
	const palettes = new Map();
	for (const [, description, constant, body] of swift.matchAll(
		/\/\/\/\s*[^\n—]+—\s*([^\n]+)\n\s*private static let (\w+Colors) = ThemePaletteColors\(([\s\S]*?)\n\s*\)/g,
	)) {
		const colors = Object.fromEntries(
			[...body.matchAll(/(\w+):\s*hex\(\s*"(#[0-9A-Fa-f]{6})"\s*\)/g)].map(([, key, hex]) => [key, hex.toUpperCase()]),
		);
		palettes.set(constant, { description: description.trim().replace(/\.$/, ''), colors });
	}

	const keys = [...new Set([...palettes.values()].flatMap(({ colors }) => Object.keys(colors)))];
	if (keys.length < 20) fail('palettes have too few colors');

	return definitions.map((theme) => {
		const palette = palettes.get(paletteConstants.get(theme.paletteId) ?? '');
		if (!palette) fail(`no palette for theme "${theme.id}"`);
		const missing = keys.filter((k) => !(k in palette.colors));
		if (missing.length) fail(`theme "${theme.id}" is missing ${missing.join(', ')}`);
		return { id: theme.id, name: theme.name, appearance: theme.appearance, description: palette.description, colors: palette.colors };
	});
}

/**
 * One rule per theme, keyed on Starlight's `data-theme` (light or dark) plus the
 * visitor's pick for that appearance (`data-light` / `data-dark` on <html>).
 * Every palette color becomes a `--ni-*` custom property.
 * @param {ReturnType<typeof parseThemeCatalog>} themes
 */
function paletteCss(themes) {
	/** @param {string} key */
	const kebab = (key) => key.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
	let printRule = '';
	const rules = themes.map((theme) => {
		const isDefault = theme.id === (theme.appearance === 'light' ? SITE_DEFAULTS.light : SITE_DEFAULTS.dark);
		const selectors = [`:root[data-theme='${theme.appearance}'][data-${theme.appearance}='${theme.id}']`];
		if (isDefault) selectors.unshift(`:root[data-theme='${theme.appearance}']`);
		if (isDefault && theme.appearance === 'dark') selectors.unshift(':root');
		const props = Object.entries(theme.colors).map(([key, hex]) => `\t--ni-${kebab(key)}: ${hex};`);
		// Text on an accent fill: the page color on dark themes, white on light ones.
		props.push(`\t--ni-on-accent: ${theme.appearance === 'dark' ? theme.colors.readerBackground : '#FFFFFF'};`);
		props.push(`\tcolor-scheme: ${theme.appearance};`);
		if (isDefault && theme.appearance === 'light') {
			printRule = `@media print {\n:root {\n${props.join('\n')}\n}\n}`;
		}
		return `/* ${theme.name}: ${theme.description} */\n${selectors.join(',\n')} {\n${props.join('\n')}\n}`;
	});
	return `/* Generated from ${THEME_CATALOG} by site/integrations/repo-docs.mjs. Do not edit. */\n\n@media not print {\n${rules.join('\n\n')}\n}\n\n${printRule}\n`;
}

/**
 * Removes the leading `# Title` line; Starlight renders the page title.
 * @param {string} markdown
 */
function stripTitle(markdown) {
	return markdown.replace(/^\s*#\s+.*\n+/, '');
}

/**
 * Rewrites Markdown links that point at repo files so they work on the site.
 * Published files map to site routes; anything else in the repo links to GitHub.
 * @param {string} markdown
 * @param {string} sourcePath repo-relative path of the file being converted
 * @param {Map<string, string>} routes
 */
export function rewriteLinks(markdown, sourcePath, routes) {
	// The parser supplies exact URL spans even for nested images, titles and
	// balanced parentheses. Keep angle brackets and all other markup intact.
	/** @type {Array<{node: {type: string, identifier?: string}, start: number, end: number}>} */
	const destinations = [];
	/** @type {import('mdast-util-from-markdown').Handle} */
	const record = function (token) {
		const node = this.stack.at(-1);
		if (!node || !('url' in node) || !node.url || /^([a-z][a-z0-9+.-]*:|#|\/|\?)/i.test(node.url)) return;
		const inset = markdown[token.start.offset] === '<' ? 1 : 0;
		destinations.push({ node, start: token.start.offset + inset, end: token.end.offset - inset });
	};
	const tree = fromMarkdown(markdown, {
		mdastExtensions: [{ exit: { resourceDestination: record, definitionDestination: record } }],
	});
	const imageRefs = new Set();
	visit(tree, 'imageReference', (node) => { imageRefs.add(node.identifier); });

	for (const { node, start, end } of destinations.reverse()) {
		const image = node.type === 'image' || (node.type === 'definition' && imageRefs.has(node.identifier));
		// Preserve Markdown escapes in paths and fragments when building fallback URLs.
		const target = markdown.slice(start, end);
		const path = target.split(/[?#]/, 1)[0];
		const repoPath = posix.join(posix.dirname(sourcePath), path);
		const base = image ? REPO_URL.replace('github.com', 'raw.githubusercontent.com') : REPO_URL + '/blob';
		const url = routes.get(repoPath) ?? (image && repoPath.startsWith('site/public/')
			? repoPath.slice('site/public'.length)
			: `${base}/${BRANCH}/${repoPath}`);
		markdown = markdown.slice(0, start) + url + target.slice(path.length) + markdown.slice(end);
	}
	return markdown;
}

/**
 * Splits ROADMAP.md into milestones for the landing page.
 * @param {string} markdown
 */
export function parseRoadmap(markdown) {
	const milestones = [];
	/** @type {any} */
	let current = null;
	for (const line of markdown.split('\n')) {
		const heading = line.match(/^##\s+(\d+(?:\.\d+)?)\.\s+(.*)$/);
		if (heading) {
			current = { number: heading[1], title: heading[2].trim(), done: 0, total: 0 };
			milestones.push(current);
			continue;
		}
		if (/^##\s/.test(line)) {
			current = null;
			continue;
		}
		if (!current) continue;
		const task = line.match(/^- \[( |x|X)\]\s+(.*)$/);
		if (task) {
			const done = task[1].toLowerCase() === 'x';
			current.total += 1;
			if (done) current.done += 1;
		}
	}
	return { milestones };
}

/**
 * ISO date of the last commit touching `path`, or null outside a git checkout.
 * @param {string} repoRoot
 * @param {string} path
 */
function gitDate(repoRoot, path) {
	try {
		const out = execFileSync('git', ['log', '-1', '--format=%cs', '--', path], {
			cwd: repoRoot,
			encoding: 'utf8',
			stdio: ['ignore', 'pipe', 'ignore'],
		}).trim();
		return out || null;
	} catch {
		return null;
	}
}

/** @param {string} path */
function isGenerated(path) {
	const marker = /^---\r?\n(?:(?!---\r?\n).*\r?\n)*---\r?\n<!-- Generated from [^\r\n]+ by site\/integrations\/repo-docs\.mjs\. Edit the original\. -->/;
	return marker.test(readFileSync(path, 'utf8'));
}

/**
 * Avoids touching unchanged files so the dev server does not reload needlessly.
 * @param {string} path
 * @param {string} contents
 */
function writeIfChanged(path, contents) {
	if (existsSync(path) && readFileSync(path, 'utf8') === contents) return;
	writeFileSync(path, contents);
}

/** @returns {import('astro').AstroIntegration} */
export default function repoDocs() {
	return {
		name: 'neonink:repo-docs',
		hooks: {
			'astro:config:setup': ({ config, logger }) => {
				const siteRoot = fileURLToPath(config.root);
				sync(siteRoot);
				logger.info(`Synced ${PAGES.length} pages from the repository`);
			},
			'astro:server:setup': ({ server, logger }) => {
				const siteRoot = server.config.root;
				const repoRoot = resolve(siteRoot, '..');
				const watched = [
					...PAGES.flatMap(({ source }) => source ? [source] : []),
					...Object.keys(ASSETS),
					THEME_CATALOG,
					'site/public/_redirects',
				].map((p) => join(repoRoot, p));
				server.watcher.add(watched);
				server.watcher.on('change', (file) => {
					if (!watched.includes(file)) return;
					sync(siteRoot);
					logger.info(`Resynced after editing ${relative(repoRoot, file)}`);
				});
			},
		},
	};
}
