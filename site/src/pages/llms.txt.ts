import type { APIRoute } from 'astro';
import release from '../data/generated/release.json';
import { PAGES, REPO_URL } from '../docs-meta.mjs';
import { site } from '../social.mjs';

export const prerender = true;

export const GET: APIRoute = () => {
	const version = release.version;
	const orderedPages = [...PAGES].sort((a, b) => a.order - b.order);
	const productPages = orderedPages.filter((page) => page.section === 'product');
	const technicalPages = orderedPages.filter((page) => page.section === 'under-the-hood');

	const formatPages = (pages: typeof orderedPages) =>
		pages.map((page) => `- [${page.title}](${new URL(`/${page.route}/`, site).href}): ${page.description}`).join('\n');

	const versionLine = version
		? `Current download: Neon Ink ${version} for Apple silicon Macs running macOS 27 or later.`
		: 'Available for Apple silicon Macs running macOS 27 or later.';

	const lines = [
		'# Neon Ink',
		'',
		'> Neon Ink is a native Mac app for taking notes in Markdown. It works with your own files and connects to Codex, Claude and other MCP apps.',
		'',
		versionLine,
		'',
		'Neon Ink opens Markdown folders and Obsidian vaults in place. It can also convert a Bear backup to Markdown. Live Preview and Source save changes to the original files, including those opened from Finder. App settings, history and caches stay outside your notes folders.',
		'',
		'In Live Preview, the paragraph you’re editing shows its Markdown while the rest of the note stays formatted. You can link to a heading, fold a section or paste an image. The reader shows text first while inline Mermaid diagrams load. It opens linked STL models in 3D and previews standalone HTML files in an isolated viewer.',
		'',
		'In 1.0 beta 23 or later, call get_markdown_guide with no arguments over MCP or run neonink markdown offline for the installed syntax guide. In Read and Live, put `![Demo](clips/demo.mp4)` on its own line to play a local MP4 from the same library.',
		'',
		'Quick Open finds notes by file or folder name. Tags group notes across folders. Smart Collections update saved searches as tags, tasks, dates and attachments change.',
		'',
		'Dictation runs on your Mac with Apple Speech or Parakeet for English. Write by Voice uses a model to turn speech into Markdown edits. Audio stays on the Mac. The service receives the transcript, full note, selection, cursor position and writing instructions.',
		'',
		'Writing tools are optional. Use your Codex or Claude Code account, or supply an OpenRouter API key. Autocomplete sends nearby text when you pause in a library where it’s enabled. Rewrite Selection sends your selection and instructions for a preview. Ask My Notes uses Claude Code or Codex to search and read libraries enabled in both Writing and Agents. You can also choose passages yourself before sending.',
		'',
		'Collect saves bookmarks, excerpts and articles as Markdown directly on the Mac without an API key. With their own Exa key, readers can search from a passage or a single plain-text bullet, compare sources and insert citations. Exa starts enabled for all libraries when a key is added. Library opt-outs persist across key changes. Web research stays in the app and is unavailable through MCP.',
		'',
		'The Codex plugin, Claude Desktop extension and neonink command-line tool use the local MCP server. Agent access starts off. All connected apps share the same permissions for each library (Off, Read Only or Read & Write). They can’t read private annotations or unsaved edits through MCP.',
		'',
		'Agent saves appear in Changes. By default, an agent calls request_review to put a saved revision in the Inbox. You can enable automatic requests for each writable library. A reviewer can share comments on a passage, compare revisions and resolve threads. Only a person can approve a revision.',
		'',
		'The server uses Streamable HTTP (MCP revision 2026-07-28) with bearer tokens in Keychain. For read_section and update_section, pass the section_id from the latest outline and omit expected_revision. Use move_document for a Markdown move or rename within one writable library. Preview with expected_revision, inspect link_changes and skipped_count, then include the returned preview_id and preview: false to commit.',
		'',
		'## Product documentation',
		'',
		formatPages(productPages),
		'',
		'## Under the hood',
		'',
		formatPages(technicalPages),
		'',
		'## Links',
		'',
		`- [Homepage](${new URL('/', site).href}): Product overview, screenshots and theme previews`,
		`- [Download for Mac](${new URL('/download', site).href}): Signed Apple silicon disk image`,
		`- [SHA-256 checksum](${new URL('/download/checksum', site).href}): Checksum for the current Mac download`,
		`- [Sample review libraries](${new URL('/download/samples', site).href}): Sample Markdown and HTML documents for trying a review`,
		`- [Sitemap](${new URL('/sitemap-index.xml', site).href}): XML sitemap index for neonink.app`,
		`- [GitHub repository](${REPO_URL}): Swift source code, issues and releases`,
		`- [License](${REPO_URL}/blob/main/LICENSE): Neon Ink License, a variant of Sentry's Functional Source License (FSL) converting each release to Apache 2.0 in one year instead of two`,
		'',
	];

	return new Response(lines.join('\n'), {
		headers: { 'Content-Type': 'text/plain; charset=utf-8' },
	});
};
