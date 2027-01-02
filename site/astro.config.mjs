// @ts-check
import { satteri } from '@astrojs/markdown-satteri';
import starlight from '@astrojs/starlight';
import { defineConfig } from 'astro/config';
import { site, socialImage } from './src/social.mjs';
import interfaceAudit from './integrations/interface-audit.mjs';
import repoDocs from './integrations/repo-docs.mjs';

export default defineConfig({
	site,
	markdown: {
		processor: satteri({
			hastPlugins: [{
				name: 'label-roadmap-tasks',
				element: {
					filter: ['input'],
					visit(node, ctx) {
						if (node.properties?.type === 'checkbox' && node.properties.disabled) {
							ctx.setProperty(node, 'aria-label', 'Task complete');
						}
					},
				},
			}],
		}),
	},
	// The homepage and short how-to clips share the campaign recordings.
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
			customCss: ['./src/styles/theme.css', './src/styles/guides.css'],
			expressiveCode: { defaultProps: { wrap: true } },
			pagefind: { ranking: { metaWeights: { title: 5, topics: 5 } } },
			components: {
				PageFrame: './src/components/DocsFrame.astro',
				Header: './src/components/DocsHeader.astro',
				PageTitle: './src/components/DocsTitle.astro',
				MarkdownContent: './src/components/DocsContent.astro',
				// The shared footer lives in DocsFrame. Some guides end with an example.
				Footer: './src/components/GuideExample.astro',
				// Appearance follows the app: System / Light / Dark plus a theme pick per appearance.
				ThemeProvider: './src/components/ThemeBoot.astro',
				ThemeSelect: './src/components/ThemePicker.astro',
			},
			// Updated to the active theme's window color by src/scripts/theme.ts.
			head: [
				{ tag: 'meta', attrs: { name: 'theme-color', content: '#0B0A10' } },
				...socialImage.map((attrs) => ({ tag: /** @type {const} */ ('meta'), attrs })),
			],
		}),
		// Keep the archive unlisted by copying it after Starlight runs Pagefind and generates the sitemap.
		interfaceAudit(),
	],
});
