import { bindings, defineConfig } from 'cf/config';

export default defineConfig({
	worker: {
		name: 'neonink-site',
		compatibilityDate: '2026-12-16',
		entrypoint: './signup.mjs',
		env: {
			ASSETS: bindings.assets(),
			SIGNUPS: bindings.rateLimit({ namespace: '1001', simple: { limit: 3, period: 60 } }),
			SIGNUP_BUDGET: bindings.rateLimit({ namespace: '1003', simple: { limit: 30, period: 60 } }),
			RECIPIENTS: bindings.rateLimit({ namespace: '1002', simple: { limit: 1, period: 60 } }),
		},
		assets: {
			runWorkerFirst: ['/api/onboarding/signup', '/*.mp4'],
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
