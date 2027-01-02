// @ts-check
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const REPO_URL = 'https://github.com/pandemicsyn/neonink';
export const BRANCH = 'main';

/**
 * Repo files published as Starlight docs pages. `route` is the site path without slashes.
 * Sidebar entries in `astro.config.mjs` keep compact navigation labels, while each page
 * title is specific for search results, browser tabs and structured data.
 *
 * @type {{
 *   source: string;
 *   route: string;
 *   section: 'product' | 'under-the-hood';
 *   title: string;
 *   description: string;
 *   order: number;
 * }[]}
 */
export const PAGES = [
	{
		source: 'README.md',
		route: 'overview',
		section: 'product',
		title: 'Neon Ink for Mac',
		description: 'Open your Markdown notes in Neon Ink, write by voice and review changes from Codex or Claude.',
		order: 1,
	},
	{
		source: 'docs/install.md',
		route: 'install',
		section: 'product',
		title: 'Install Neon Ink on your Mac',
		description:
			'Download Neon Ink, open your first folder and try the Field Notes sample. You can set up writing tools now or come back to them later.',
		order: 2,
	},
	{
		source: 'docs/mcp.md',
		route: 'mcp',
		section: 'product',
		title: 'Connect Codex, Claude and other MCP apps',
		description:
			'Set up the Codex plugin or Claude Desktop extension. Choose which libraries your agents can read and which they can edit.',
		order: 3,
	},
	{
		source: 'docs/accessibility.md',
		route: 'accessibility',
		section: 'product',
		title: 'Keyboard shortcuts and VoiceOver',
		description:
			'Find a note, edit Markdown and review changes with the keyboard or VoiceOver.',
		order: 4,
	},
	{
		source: 'docs/themes.md',
		route: 'themes',
		section: 'product',
		title: 'Themes and reading preferences',
		description: 'Choose light and dark themes, adjust the text size and line spacing, or make your own theme.',
		order: 5,
	},
	{
		source: 'docs/releases.md',
		route: 'releases',
		section: 'product',
		title: 'Neon Ink release notes',
		description: 'New features, fixes and downloads for each version of Neon Ink for Mac.',
		order: 6,
	},
	{
		source: 'ROADMAP.md',
		route: 'roadmap',
		section: 'product',
		title: 'Neon Ink roadmap',
		description: 'See what’s available in the current beta and what we’re working on next.',
		order: 7,
	},
	{
		source: 'docs/features.md',
		route: 'features',
		section: 'product',
		title: 'Using Neon Ink',
		description: 'Learn how to edit Markdown, organize notes with tags and Smart Collections, dictate on your Mac and review changes from an agent.',
		order: 8,
	},
	{
		source: 'Sources/NeonInkDesktop/MarkdownGuide.md',
		route: 'markdown',
		section: 'product',
		title: 'Writing Markdown for Neon Ink',
		description: 'Find supported Markdown syntax, wiki links, tags, tables, Mermaid diagrams, images and inline MP4 examples for Read and Live.',
		order: 9,
	},
	{
		source: 'docs/architecture.md',
		route: 'architecture',
		section: 'under-the-hood',
		title: 'How Neon Ink works',
		description:
			'How Neon Ink saves edits, indexes your files and handles access to notes through the local MCP server.',
		order: 10,
	},
	{
		source: 'docs/research.md',
		route: 'research',
		section: 'under-the-hood',
		title: 'Markdown reader benchmarks',
		description: 'How we tested Markdown rendering and scrolling in large files on the Mac.',
		order: 11,
	},
];

/**
 * Extracts the current release version from `public/_redirects` (for example `1.0.0-beta.5`).
 * @param {string} siteRoot
 * @returns {string | null}
 */
export function readReleaseVersion(siteRoot) {
	const redirectsPath = join(siteRoot, 'public/_redirects');
	if (!existsSync(redirectsPath)) return null;
	const match = readFileSync(redirectsPath, 'utf8').match(/\/releases\/download\/v([^\s/]+)\//);
	return match ? match[1] : null;
}
