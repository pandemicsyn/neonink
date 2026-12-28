import { defineConfig } from 'cf/config';

// neonink.app is fully prerendered by Astro, so it deploys as an assets-only
// Worker: no entrypoint, and every request is answered from the files in dist/.
export default defineConfig({
	worker: {
		name: 'neonink-site',
		compatibilityDate: '2026-12-16',
		assets: {
			htmlHandling: 'auto-trailing-slash',
			notFoundHandling: '404-page',
		},
		domains: ['neonink.app'],
		// The site has no deploy previews, so versions get no workers.dev preview URL.
		previewUrls: false,
		observability: {
			enabled: true,
		},
	},
});
