import { defineConfig } from 'cf/config';

// neonink.app is fully prerendered by Astro, so it deploys as an assets-only
// Worker: no entrypoint, and every request is answered from the files in dist/.
// Build with `astro build`, then deploy with `cf deploy ./dist` (`pnpm deploy`).
export default defineConfig({
	worker: {
		name: 'neonink-site',
		compatibilityDate: '2026-12-16',
		assets: {
			htmlHandling: 'auto-trailing-slash',
			notFoundHandling: '404-page',
		},
		domains: ['neonink.app'],
		// Pull request previews get a workers.dev URL; production stays on neonink.app only.
		previewUrls: true,
		observability: {
			enabled: true,
		},
	},
});
