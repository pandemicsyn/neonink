// @ts-check
import starlight from '@astrojs/starlight';
import { defineConfig } from 'astro/config';
import { site, socialImage } from './src/social.mjs';
import repoDocs from './integrations/repo-docs.mjs';

const repo = 'https://github.com/pandemicsyn/neonink';

// https://astro.build/config
export default defineConfig({
	site,
	integrations: [
		// Runs first so the generated pages exist before Starlight loads content.
		repoDocs(),
		starlight({
			title: 'Neon Ink',
			description:
				'A home for the Markdown you already have. A reading-first personal knowledge base for macOS, with libraries you can share with AI agents over MCP.',
			logo: { src: './src/assets/logo.svg', alt: 'Neon Ink' },
			favicon: '/favicon.svg',
			social: [{ icon: 'github', label: 'GitHub', href: repo }],
			editLink: { baseUrl: `${repo}/edit/main/site/` },
			customCss: ['./src/styles/theme.css'],
			components: {
				// Appearance follows the app: System / Light / Dark plus a theme pick per appearance.
				ThemeProvider: './src/components/ThemeProvider.astro',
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
						{ label: 'Roadmap', slug: 'roadmap' },
						{ label: 'Feature catalog', slug: 'features' },
						{ label: 'Themes', slug: 'themes' },
						{ label: 'Connect an agent', slug: 'mcp' },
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
	],
});
