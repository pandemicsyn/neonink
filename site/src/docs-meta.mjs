// @ts-check
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const REPO_URL = 'https://github.com/pandemicsyn/neonink';
export const BRANCH = 'main';

/**
 * Routes are also paths under docs/ unless a source is specified. A directory
 * has no Markdown source. Its entries come from this list, in reading order.
 * @param {string} route
 * @param {string} title
 * @param {string} description
 * @param {{label?: string, source?: string | null}} [options]
 */
function page(route, title, description, { label = title, source = 'docs/' + route + '.md' } = {}) {
	return { route, title, label, description, source, href: '/' + route + '/' };
}

const directories = [
	page('docs', 'Neon Ink guides', 'Open your notes on Mac, bring a library from Bear or Obsidian, or review a draft from an agent.', { label: 'Docs', source: null }),
	page('guides', 'All guides', 'Browse instructions for writing, organizing notes, reviewing drafts and fixing problems in Neon Ink.', { source: null }),
	page('compare', 'Compare note apps on Mac', 'Compare Neon Ink with Bear and Obsidian. See which notes are copied and which files both apps can edit.', { label: 'Compare', source: null }),
	page('developers', 'Developers', 'Use the Neon Ink command line and MCP tools. Read about the importer, app architecture and reader benchmarks.', { source: null }),
];

export const GUIDE_GROUPS = [
	{
		label: 'Start here',
		pages: [
			page('install', 'Install Neon Ink on your Mac', 'Download the Mac app, verify the disk image, check for updates or remove Neon Ink.', { label: 'Install on Mac' }),
			page('guides/open-folder', 'Open a folder', 'Add a folder as a library and find your first Markdown note. Your files stay where they are.'),
			page('guides/open-file', 'Open one Markdown file', 'Open a file from Finder, edit it in place and recover changes in a standalone window.'),
			page('guides/field-notes', 'Try Field Notes', 'Explore the sample library, find the Iceland shoot plan and return to your own notes.'),
			page('guides/import-bear', 'Import notes from Bear', 'Preview a Bear backup or export, check for encrypted notes and save Markdown copies in a new folder.'),
			page('guides/obsidian-vault', 'Open an Obsidian vault', 'Open your existing vault in Neon Ink. Check skipped files, follow a wiki link and see where edits are saved.'),
			page('guides/writing-tools', 'Choose writing tools', 'Choose a service and model for each writing tool or skip setup. Find out when a provider receives text.'),
		],
	},
	{
		label: 'Read and write',
		pages: [
			page('guides/editor', 'Choose Read, Live or Source', 'Switch between reading and editing Markdown, save your work and return to the same paragraph.'),
			page('guides/create-note', 'Create a note', 'Choose a folder, name a new Markdown file and start writing. Learn when a blank note is saved.'),
			page('guides/reading', 'Read a long note', 'Jump to a heading, fold a section, enter Focus and return to the passage you were reading.'),
			page('guides/links', 'Link notes and headings', 'Insert a wiki link, choose between matching names and follow backlinks to the original passage.'),
			page('guides/attachments', 'Add images, files and video', 'Paste an image, link a file or play a local MP4 in a note. See where attachments are stored.'),
			page('guides/dictate', 'Dictate on your Mac', 'Insert spoken words at the cursor with Apple Speech or Parakeet. Dictation works without a writing service.'),
			page('guides/write-by-voice', 'Write by Voice', 'Ask for an edit out loud, see what goes to your service and undo a change to your note.'),
			page('guides/autocomplete', 'Use Autocomplete', 'Pick the libraries where you want writing suggestions, accept or dismiss a suggestion and turn the service off.'),
			page('guides/ask', 'Ask about your notes', 'Let a read-only agent search shared libraries or choose passages yourself. Check sources and add an answer to another note.'),
			page('guides/commands', 'Save and run commands', 'Make a checklist, preview a rewrite or save a command to clip selections into a research note.'),
			page('guides/collect', 'Save a web page', 'Use Collect to save a bookmark, excerpt or article as Markdown with a link back to the source.'),
			page('guides/cite', 'Find and cite sources', 'Review a search before sending it to Exa. Compare sources and add a citation to your note.'),
		],
	},
	{
		label: 'Find and organize',
		pages: [
			page('guides/find-notes', 'Find a note or passage', 'Find a file by name with Quick Open, search across libraries or find a phrase in the current note.'),
			page('guides/tags', 'Browse tags', 'Add a nested tag, search by tag and preview the notes affected by a rename or merge.'),
			page('guides/collections', 'Save a Smart Collection', 'Save a search for unfinished tasks across folders and see what happens when you finish one.'),
			page('guides/icloud', 'Open a note in iCloud Drive', 'Download a single note or attachment and prepare a folder for offline reading.'),
			page('guides/organize', 'Organize files and folders', 'Make a folder, duplicate a note or keep a file in Favorites without moving it.'),
			page('guides/move', 'Move or rename a note', 'Preview a new location, check the links that will change and recover from an interrupted move.'),
			page('guides/trash', 'Move a note to the Trash', 'See what goes to the Mac Trash, undo a move and check what happens to comments and history.'),
			page('guides/libraries', 'Manage your libraries', 'Rename a library, exclude paths from search or remove a folder from Neon Ink without deleting the files.'),
		],
	},
	{
		label: 'Review with agents',
		pages: [
			page('mcp', 'Connect an agent to Neon Ink', 'Connect Codex, Claude Desktop or another MCP app to Neon Ink and confirm which libraries it can see.', { label: 'Connect an app' }),
			page('agents/access', 'Choose what agents can access', 'Share a library as read only or allow edits. Preview files and comments, pause access or stop sharing.'),
			page('guides/review', 'Review an agent’s draft', 'Ask about a passage in Inbox, compare the revision and approve the saved version you reviewed.'),
			page('guides/sample-review', 'Try a review with sample notes', 'Practice sharing a question and comparing a revision with a downloaded copy of Field Notes.'),
			page('guides/comments', 'Leave a note or comment', 'Keep a highlight or note private, share feedback with agents and reattach a comment when a passage moves.'),
			page('guides/ask-agent', 'Work with an agent', 'Let Codex or Claude Code work across shared libraries and set instructions for Ask and Write by Voice.'),
			page('agents/codex', 'Connect Codex', 'Set up the Neon Ink plugin in Codex and ask for a review request in your Inbox.'),
			page('agents/claude-desktop', 'Connect Claude Desktop', 'Install the extension from Neon Ink, review Claude’s prompts and check the connection.'),
			page('agents/other-apps', 'Connect other MCP apps', 'Connect Claude Code, Cursor, Grok Bot or another local client. Keep the sign-in token private.'),
		],
	},
	{
		label: 'Fix a problem',
		pages: [
			page('guides/recover-edits', 'Recover unsaved changes', 'Restore a private recovery copy or compare your changes with the saved file before writing to disk.'),
			page('guides/missing-request', 'Find a missing review request', 'Look in Changes when Inbox is empty and choose when an agent save should request review.'),
			page('guides/reconnect-folder', 'Reconnect a folder', 'Bring an offline library back after a drive disconnects or a folder moves. Check access before reconnecting.'),
			page('guides/missing-attachments', 'Find a missing attachment', 'Check the path, library and download when an image or linked file is unavailable.'),
			page('guides/agent-connection', 'Fix an agent connection', 'Check the server, reconnect a client and respond to a sign-in or Keychain prompt.'),
		],
	},
	{
		label: 'Reference',
		pages: [
			page('accessibility', 'Keyboard shortcuts and VoiceOver', 'Find, edit and review notes with the keyboard or VoiceOver.', { label: 'Keyboard and VoiceOver' }),
			page('themes', 'Themes and reading preferences', 'Choose light and dark themes, adjust reading width and line spacing, or make your own theme.', { label: 'Themes' }),
			page('guides/search-filters', 'Search filters', 'Look up the syntax for tags, attachments, dates and unfinished tasks in search and Smart Collections.'),
			page('markdown', 'Writing Markdown for Neon Ink', 'Find supported Markdown syntax, wiki links, tags, tables, Mermaid diagrams, images and inline MP4 examples for Read and Live.', { label: 'Writing Markdown', source: 'Sources/NeonInkDesktop/MarkdownGuide.md' }),
			page('guides/formats', 'Supported formats', 'Check how Neon Ink displays Markdown, HTML, Mermaid diagrams, MP4 video and 3D models.'),
			page('guides/privacy', 'Privacy and sharing', 'See what stays on your Mac, what writing and research services receive and how to change diagnostics.'),
			page('guides/usage', 'Usage and costs', 'Review estimated spending, request counts and local writing activity. Pause or clear usage history.'),
		],
	},
];

export const COMPARISONS = {
	label: 'Compare',
	pages: [
		{
			...page('compare/bear', 'Neon Ink vs Bear Notes on Mac', 'Compare sync, costs and agent access. See how importing a Bear export changes tags and links in the Markdown copies.', { label: 'Neon Ink vs Bear' }),
			app: 'Bear', guide: 'guides/import-bear', result: 'Save copies in a new folder.',
		},
		{
			...page('compare/obsidian', 'Neon Ink vs Obsidian on Mac', 'See which vault files both apps edit, how Neon Ink displays wiki links and comments, and when you’ll need Obsidian for plugins.', { label: 'Neon Ink vs Obsidian' }),
			app: 'Obsidian', guide: 'guides/obsidian-vault', result: 'Edit the same files in both apps.',
		},
	],
};

export const DEVELOPERS = {
	label: 'Developers',
	pages: [
		page('developers/command-line', 'Use the command line', 'Install the neonink command, save a local sign-in and preview a revision from Terminal.'),
		page('developers/mcp', 'MCP server and errors', 'Configure Streamable HTTP, handle notifications and recover from MCP errors.'),
		page('developers/tools', 'MCP tools', 'Look up tool names, grants and parameters for search, saved revisions, moves and review requests.'),
		page('developers/comments', 'Shared comment protocol', 'Read comment threads, page through replies and handle conflicts through MCP.'),
		page('developers/bear-import', 'Bear import API', 'Preview and commit a Bear conversion with NeonInkCore. Inspect paths, warnings and import limits.'),
		page('architecture', 'How Neon Ink works', 'How Neon Ink saves edits, indexes files and manages access to notes through the local MCP server.', { label: 'Architecture' }),
		page('research', 'Markdown reader benchmarks', 'How we tested Markdown rendering and scrolling in large files on the Mac.', { label: 'Reader benchmarks' }),
	],
};

export const PROJECT = {
	label: 'Project',
	pages: [
		page('releases', 'Neon Ink release notes', 'New features, fixes and downloads for each version of Neon Ink for Mac.', { label: 'Release notes' }),
		page('roadmap', 'Neon Ink roadmap', 'Follow the project milestones, verification notes and plans for future releases.', { label: 'Roadmap', source: 'ROADMAP.md' }),
	],
};

export const GROUPS = [...GUIDE_GROUPS, COMPARISONS, DEVELOPERS, PROJECT];
export const PAGES = [...directories, ...GROUPS.flatMap((group) => group.pages)];

/** @param {string} route */
export function getPage(route) {
	const result = PAGES.find((p) => p.route === route);
	if (!result) throw new Error('Unknown documentation route: ' + route);
	return result;
}

/** @param {string} route */
export function groupFor(route) {
	return GROUPS.find((group) => group.pages.some((p) => p.route === route));
}

/** Shared by visible breadcrumbs and Schema.org. @param {string} route */
export function breadcrumbs(route) {
	const group = groupFor(route);
	if (group === COMPARISONS) return [getPage('compare')];
	if (group === DEVELOPERS) return [getPage('developers')];
	if (group === PROJECT || route === 'guides') return [getPage('docs')];
	if (group) return [getPage('docs'), getPage('guides')];
	return [];
}

/** @param {string} siteRoot */
export function readReleaseVersion(siteRoot) {
	const redirectsPath = join(siteRoot, 'public/_redirects');
	if (!existsSync(redirectsPath)) return null;
	const match = readFileSync(redirectsPath, 'utf8').match(/\/releases\/download\/v([^\s/]+)\//);
	return match ? match[1] : null;
}
