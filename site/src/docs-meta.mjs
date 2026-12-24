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
		title: 'Markdown workspace for Mac and AI agents',
		description: 'Read and edit Markdown on Mac and review AI agent revisions in a native local-folder workspace.',
		order: 1,
	},
	{
		source: 'docs/install.md',
		route: 'install',
		section: 'product',
		title: 'Install on Mac and try a Markdown agent review',
		description:
			'Download the Neon Ink Mac beta, open a Markdown folder, try an AI agent review with sample documents and remove the app safely.',
		order: 2,
	},
	{
		source: 'docs/mcp.md',
		route: 'mcp',
		section: 'product',
		title: 'Connect AI agents to Mac Markdown libraries over MCP',
		description:
			'Turn on the local MCP server, share a Mac project folder and let an AI agent revise Markdown or HTML and reply to shared review comments.',
		order: 3,
	},
	{
		source: 'docs/accessibility.md',
		route: 'accessibility',
		section: 'product',
		title: 'Mac keyboard shortcuts and VoiceOver for Markdown',
		description:
			'Use Mac keyboard shortcuts and VoiceOver to navigate Markdown documents, check private notes and review agent changes.',
		order: 4,
	},
	{
		source: 'docs/themes.md',
		route: 'themes',
		section: 'product',
		title: 'Light and dark Markdown themes for Mac',
		description: 'Pair light and dark Markdown reading themes on Mac, customize palettes and keep typography independent of color.',
		order: 5,
	},
	{
		source: 'docs/releases.md',
		route: 'releases',
		section: 'product',
		title: 'Mac release notes for Markdown and agent review',
		description: 'What changed in each Neon Ink beta for Mac, covering Markdown editing, local libraries and AI agent review.',
		order: 6,
	},
	{
		source: 'ROADMAP.md',
		route: 'roadmap',
		section: 'product',
		title: 'Mac Markdown and AI agent roadmap',
		description: 'Follow Neon Ink development for Mac Markdown reading, editing, local libraries and AI agent review milestones.',
		order: 7,
	},
	{
		source: 'docs/features.md',
		route: 'features',
		section: 'product',
		title: 'Markdown reading, editing and agent review features',
		description: 'Explore Neon Ink features for Mac Markdown reading, Live Preview editing, local libraries and AI agent workflows.',
		order: 8,
	},
	{
		source: 'docs/architecture.md',
		route: 'architecture',
		section: 'under-the-hood',
		title: 'Mac Markdown app and local MCP architecture',
		description:
			'How the native Mac app, local MCP server for agents, Markdown editor, review stores and isolated HTML preview keep files on disk.',
		order: 9,
	},
	{
		source: 'docs/research.md',
		route: 'research',
		section: 'under-the-hood',
		title: 'Mac Markdown reader benchmarks and research',
		description: 'Swift Markdown renderer benchmarks, Mac reader prototypes and large-file scroll tests.',
		order: 10,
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
