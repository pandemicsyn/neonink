// Attach the single, dependency-free Worker module to Astro's existing build.
import { copyFile, mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import {
	cleanBuildOutputDir, getWorkerBundleDir, writeAssets, writeRootConfig, writeWorkerConfig,
} from '@cloudflare/build-output-utils';
import config from '../cloudflare.config.ts';

const { worker } = config;
const root = process.cwd();
const bundle = getWorkerBundleDir(root);
await cleanBuildOutputDir(root);
await mkdir(bundle, { recursive: true });
await copyFile(worker.entrypoint, resolve(bundle, 'signup.mjs'));
await writeAssets({ root, sourceDirectory: resolve('dist') });
await writeRootConfig({ root, buildContext: { mode: 'production', isPreview: false } });
await writeWorkerConfig({
	root, config: worker,
	manifest: { type: 'complete', mainModule: 'signup.mjs', modules: { 'signup.mjs': { type: 'esm' } } },
});
