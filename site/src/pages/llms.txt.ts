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
		'> For everything you write. And everything your agents write. A native Markdown workspace for Mac that opens local folders in place and includes an optional local MCP server for reviewing AI agent revisions.',
		'',
		versionLine,
		'',
		'Neon Ink keeps files on disk as the source of truth and never stores app state or caches inside user library folders. New notes start as Markdown files in the selected folder. Live Preview and Source save edits automatically, including in files opened from Finder. Writers can link to notes and headings, pick tags as they type, paste images, drop STL models and fold sections and lists. Smart collections keep saved searches up to date as tasks, tags, dates and attachments change. Readers can browse nested folders, preview standalone HTML files in an isolated sandbox, view Mermaid diagrams and 3D STL models, open Obsidian vaults in place, convert Bear backups, and customize light and dark theme pairs.',
		'',
		'Collect saves bookmarks, excerpts and articles as Markdown directly on the Mac without an API key. With their own Exa key, readers can search from a passage or a single plain-text bullet, compare sources and insert citations. Exa starts enabled for all libraries when a key is added. Library opt-outs persist across key changes. Web research stays in the app and is unavailable through MCP.',
		'',
		'AI agent access is optional and starts off. When enabled, Neon Ink runs a local Streamable HTTP MCP server (protocol revision 2026-07-28) with Keychain bearer tokens and per-library Off, Read Only, or Read & Write grants. The neonink command-line tool uses the same library permissions. For read_section and update_section, pass the section_id from the latest outline and omit expected_revision. Use move_document for a Markdown move or rename within one writable library. Preview with expected_revision, inspect link_changes and skipped_count, then include the returned preview_id and preview: false to commit. Private notes and unsaved changes stay inaccessible over MCP. Reviewers can share comments in context, compare revisions and resolve threads. Agent saves appear in Changes. By default, an agent calls request_review to put a saved revision in Inbox. People can opt into automatic requests for each writable library. Only a person can approve a revision.',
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
		`- [Homepage](${new URL('/', site).href}): Overview, live theme gallery and milestone progress`,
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
