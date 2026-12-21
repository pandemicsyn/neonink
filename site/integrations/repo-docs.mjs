// @ts-check
/**
 * Publishes the repository's product docs on the site.
 *
 * README.md, ROADMAP.md and docs/*.md stay the single source of truth. On every
 * `astro dev` and `astro build`, this integration copies them into Starlight's
 * content folder with frontmatter, rewrites repo-relative links to site routes,
 * copies the interactive reader study into `public/`, writes a roadmap summary
 * that the landing page uses for milestone progress, and turns the app's
 * built-in themes (Sources/NeonInkCore/ThemeCatalog.swift) into site palettes.
 *
 * Generated files are listed in site/.gitignore. Edit the originals instead.
 */
import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO_URL = 'https://github.com/pandemicsyn/neonink';
const BRANCH = 'main';

/**
 * Repo files published as pages. `route` is the site path without slashes.
 * @type {{ source: string; route: string; title: string; description: string; order: number }[]}
 */
const PAGES = [
	{
		source: 'README.md',
		route: 'overview',
		title: 'Overview',
		description: 'Read Markdown and review agent revisions in a native workspace for Mac.',
		order: 1,
	},
	{
		source: 'docs/install.md',
		route: 'install',
		title: 'Install and try Neon Ink',
		description: 'Download the Mac beta, open a folder, try a review with sample documents and remove the app safely.',
		order: 2,
	},
	{
		source: 'docs/accessibility.md',
		route: 'accessibility',
		title: 'Keyboard navigation and accessibility',
		description: 'Use keyboard shortcuts and VoiceOver to navigate documents, check private notes and review changes.',
		order: 4,
	},
	{
		source: 'docs/releases.md',
		route: 'releases',
		title: 'Release notes',
		description: 'What changed in each Neon Ink beta for Mac.',
		order: 6,
	},
	{
		source: 'ROADMAP.md',
		route: 'roadmap',
		title: 'Roadmap',
		description: 'Follow Neon Ink development and the checks behind each milestone.',
		order: 7,
	},
	{
		source: 'docs/features.md',
		route: 'features',
		title: 'Feature catalog',
		description: 'Every idea for reading, writing, libraries and agent workflows.',
		order: 8,
	},
	{
		source: 'docs/themes.md',
		route: 'themes',
		title: 'Themes',
		description: 'Light and dark theme pairs, the launch palette and custom themes.',
		order: 5,
	},
	{
		source: 'docs/mcp.md',
		route: 'mcp',
		title: 'Connect an agent to Neon Ink',
		description: 'Turn on the local MCP server, share a project folder and let an agent submit revisions and reply to shared review comments.',
		order: 3,
	},
	{
		source: 'docs/architecture.md',
		route: 'architecture',
		title: 'Architecture',
		description: 'How the Mac app, local MCP server, Markdown editor, separated review stores and isolated HTML preview keep files on disk.',
		order: 9,
	},
	{
		source: 'docs/research.md',
		route: 'research',
		title: 'Research notes',
		description: 'Swift Markdown renderer benchmarks, prototypes and large-file tests.',
		order: 10,
	},
];

/** Non-Markdown repo files the site serves directly. Keys are repo paths. */
const ASSETS = {
	'docs/reader-study.html': 'research/reader-study.html',
};

// The report and the original screenshots live together on pr-assets. Pin the
// reviewed snapshot so later uploads there cannot change the production site.
const AUDIT = '1c1438f00c5b7357e2b713e8e1266d87d462c5e6:audits/beta-1';

/** @param {URL} dir Astro's freshly built static output. */
function publishAudit(dir) {
	const destination = fileURLToPath(new URL('audit/', dir));
	let archive;
	try {
		archive = execFileSync('git', ['archive', '--format=tar', AUDIT], {
			// git archive implicitly limits the tree to the current directory.
			cwd: fileURLToPath(new URL('../..', import.meta.url)),
			maxBuffer: 32 * 1024 * 1024,
		});
	} catch (cause) {
		throw new Error('Cannot read the interface audit. Run `git fetch origin pr-assets` before building.', { cause });
	}
	mkdirSync(destination, { recursive: true });
	execFileSync('tar', ['-xf', '-', '-C', destination], { input: archive });
	if (!existsSync(join(destination, 'index.html'))) throw new Error('Missing /audit/index.html in the snapshot.');
}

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

	/** @type {Map<string, string>} repo path → site URL */
	const routes = new Map(PAGES.map((p) => [p.source, `/${p.route}/`]));
	// Workers static assets serve /x.html at /x, so link to the clean URL.
	for (const [from, to] of Object.entries(ASSETS)) routes.set(from, `/${to.replace(/\.html$/, '')}`);

	for (const page of PAGES) {
		const sourcePath = join(repoRoot, page.source);
		const markdown = readFileSync(sourcePath, 'utf8');
		const body = rewriteLinks(stripTitle(markdown), page.source, routes);
		const lastUpdated = gitDate(repoRoot, page.source);
		const frontmatter = [
			'---',
			`title: ${JSON.stringify(page.title)}`,
			`description: ${JSON.stringify(page.description)}`,
			lastUpdated ? `lastUpdated: ${lastUpdated}` : null,
			'sidebar:',
			`  order: ${page.order}`,
			'---',
			`<!-- Generated from ${page.source} by site/integrations/repo-docs.mjs. Edit the original. -->`,
		]
			.filter(Boolean)
			.join('\n');
		writeIfChanged(join(contentDir, `${page.route}.md`), `${frontmatter}\n\n${body}`);
	}

	for (const [from, to] of Object.entries(ASSETS)) {
		const target = join(publicDir, to);
		mkdirSync(dirname(target), { recursive: true });
		copyFileSync(join(repoRoot, from), target);
	}

	const roadmap = parseRoadmap(readFileSync(join(repoRoot, 'ROADMAP.md'), 'utf8'));
	writeIfChanged(join(dataDir, 'roadmap.json'), `${JSON.stringify(roadmap, null, '\t')}\n`);

	const themes = parseThemeCatalog(readFileSync(join(repoRoot, THEME_CATALOG), 'utf8'));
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
function parseThemeCatalog(swift) {
	const fail = (why) => {
		throw new Error(`Could not read themes from ${THEME_CATALOG}: ${why}`);
	};

	const definitions = [
		...swift.matchAll(
			/ThemeDefinition\(\s*id:\s*"([^"]+)",\s*name:\s*"([^"]+)",\s*appearance:\s*\.(light|dark),[\s\S]*?basePaletteID:\s*"([^"]+)"\s*\)/g,
		),
	].map(([, id, name, appearance, paletteId]) => ({ id, name, appearance, paletteId }));
	if (definitions.length === 0) fail('found no ThemeDefinition entries');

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
			[...body.matchAll(/(\w+):\s*hex\("(#[0-9A-Fa-f]{6})"\)/g)].map(([, key, hex]) => [key, hex.toUpperCase()]),
		);
		palettes.set(constant, { description: description.trim().replace(/\.$/, ''), colors });
	}

	const keys = Object.keys(palettes.values().next().value?.colors ?? {});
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
	const kebab = (key) => key.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
	const rules = themes.map((theme) => {
		const isDefault = SITE_DEFAULTS[theme.appearance] === theme.id;
		const selectors = [`:root[data-theme='${theme.appearance}'][data-${theme.appearance}='${theme.id}']`];
		if (isDefault) selectors.unshift(`:root[data-theme='${theme.appearance}']`);
		if (isDefault && theme.appearance === 'dark') selectors.unshift(':root');
		const props = Object.entries(theme.colors).map(([key, hex]) => `\t--ni-${kebab(key)}: ${hex};`);
		// Text on an accent fill: the page color on dark themes, white on light ones.
		props.push(`\t--ni-on-accent: ${theme.appearance === 'dark' ? theme.colors.readerBackground : '#FFFFFF'};`);
		props.push(`\tcolor-scheme: ${theme.appearance};`);
		return `/* ${theme.name}: ${theme.description} */\n${selectors.join(',\n')} {\n${props.join('\n')}\n}`;
	});
	return `/* Generated from ${THEME_CATALOG} by site/integrations/repo-docs.mjs. Do not edit. */\n\n${rules.join('\n\n')}\n`;
}

/** Removes the leading `# Title` line; Starlight renders the page title. */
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
function rewriteLinks(markdown, sourcePath, routes) {
	return markdown.replace(/\]\(([^)\s]+)\)/g, (match, target) => {
		if (/^([a-z]+:|#|\/)/i.test(target)) return match;
		const [path, hash = ''] = target.split('#');
		const repoPath = posix.normalize(posix.join(posix.dirname(sourcePath), path));
		const fragment = hash ? `#${hash}` : '';
		if (routes.has(repoPath)) return `](${routes.get(repoPath)}${fragment})`;
		return `](${REPO_URL}/blob/${BRANCH}/${repoPath}${fragment})`;
	});
}

/**
 * Splits ROADMAP.md into milestones for the landing page.
 * @param {string} markdown
 */
function parseRoadmap(markdown) {
	const milestones = [];
	/** @type {any} */
	let current = null;
	for (const line of markdown.split('\n')) {
		const heading = line.match(/^##\s+(\d+)\.\s+(.*)$/);
		if (heading) {
			current = { number: Number(heading[1]), title: heading[2].trim(), done: 0, total: 0, items: [] };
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
			current.items.push({ done, text: plainText(task[2]) });
			continue;
		}
		const ready = line.match(/^\*\*Ready when\*\*\s+(.*)$/);
		if (ready) current.readyWhen = plainText(ready[1]);
	}
	const done = milestones.reduce((n, m) => n + m.done, 0);
	const total = milestones.reduce((n, m) => n + m.total, 0);
	return { done, total, milestones };
}

/** Drops Markdown link and emphasis syntax for use in plain-text UI. */
function plainText(markdown) {
	return markdown
		.replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
		.replace(/\*\*([^*]+)\*\*/g, '$1')
		.replace(/`([^`]+)`/g, '$1')
		.trim();
}

/** ISO date of the last commit touching `path`, or null outside a git checkout. */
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

/** Avoids touching unchanged files so the dev server does not reload needlessly. */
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
			'astro:build:done': ({ dir, logger }) => {
				publishAudit(dir);
				logger.info('Published the interface audit at /audit/');
			},
			'astro:server:setup': ({ server, logger }) => {
				const siteRoot = server.config.root;
				const repoRoot = resolve(siteRoot, '..');
				const watched = [...PAGES.map((p) => p.source), ...Object.keys(ASSETS), THEME_CATALOG].map((p) => join(repoRoot, p));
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
