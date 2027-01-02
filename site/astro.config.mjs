// @ts-check
import starlight from '@astrojs/starlight';
import { defineConfig } from 'astro/config';
import { site, socialImage } from './src/social.mjs';
import interfaceAudit from './integrations/interface-audit.mjs';
import repoDocs from './integrations/repo-docs.mjs';

export default defineConfig({
	site,
	// The homepage links to one recording in the demo folder.
	vite: {
		server: { fs: { allow: ['.', '../demo/media/ten-days'] } },
	},
	integrations: [
		// Runs first so the generated pages exist before Starlight loads content.
		repoDocs(),
		starlight({
			title: 'Neon Ink',
			description:
				'A native Mac app for taking notes in Markdown, with on-device dictation and optional support for Codex and Claude.',
			logo: { src: './src/assets/logo.svg', alt: 'Neon Ink' },
			favicon: '/favicon.svg',
			customCss: ['./src/styles/theme.css'],
			components: {
				// Appearance follows the app: System / Light / Dark plus a theme pick per appearance.
				ThemeProvider: './src/components/ThemeBoot.astro',
				ThemeSelect: './src/components/ThemePicker.astro',
			},
			// Updated to the active theme's window color by src/scripts/theme.ts.
			head: [
				{ tag: 'meta', attrs: { name: 'theme-color', content: '#0B0A10' } },
				...socialImage.map((attrs) => ({ tag: /** @type {const} */ ('meta'), attrs })),
			],
			sidebar: [
				{
					label: 'Product',
					items: [
						{ label: 'Overview', slug: 'overview' },
						{ label: 'Install and try Neon Ink', slug: 'install' },
						{ label: 'Connect an agent', slug: 'mcp' },
						{ label: 'Keyboard and VoiceOver', slug: 'accessibility' },
						{ label: 'Themes', slug: 'themes' },
						{ label: 'Release notes', slug: 'releases' },
						{ label: 'Roadmap', slug: 'roadmap' },
						{ label: 'Writing Markdown', slug: 'markdown' },
						{ label: 'Feature catalog', slug: 'features' },
					],
				},
				{
					label: 'Under the hood',
					items: [
						{ label: 'Architecture', slug: 'architecture' },
						{ label: 'Research notes', slug: 'research' },
					],
				},
			],
		}),
		// Keep the archive unlisted by copying it after Starlight runs Pagefind and generates the sitemap.
		interfaceAudit(),
	],
});
