// @ts-check
import { execFileSync } from 'node:child_process';
import { appendFileSync, copyFileSync, lstatSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { basename } from 'node:path';
import { fileURLToPath } from 'node:url';

const READER_COMMIT = '9a4d1c5d3ef1fc35c5ff311fcc86f0b45f569e7e';
// Only Beta 1 needs sibling files. Every newer report contains its own images.
const AUDIT_COMMIT = '6f642ddae199ed6ec3153e755127c17abdc0d6ac';
const REPORTS = ['beta-1', 'm7', 'm7-creation', 'm7-fixes'];
const FONTS = [
	'@fontsource-variable/inter/files/inter-latin-wght-normal.woff2',
	'@fontsource/instrument-serif/files/instrument-serif-latin-400-normal.woff2',
	'@fontsource/instrument-serif/files/instrument-serif-latin-400-italic.woff2',
];

/** @param {string} slug */
function readSnapshot(slug) {
	const tree = `${AUDIT_COMMIT}:audits/${slug}`;
	try {
		const paths = slug === 'beta-1' ? [] : ['index.html'];
		return execFileSync('git', ['archive', '--format=tar', tree, ...paths], {
			// git archive implicitly limits the tree to the current directory.
			cwd: fileURLToPath(new URL('../..', import.meta.url)),
			maxBuffer: 64 * 1024 * 1024,
		});
	} catch (cause) {
		throw new Error(`Cannot read ${tree}. Run \`git fetch origin pr-assets\` before building.`, { cause });
	}
}

/** @param {URL} destination */
function writeIndex(destination) {
	// Reuse the study's four screenshots without publishing a separate image collection.
	const study = readFileSync(new URL('m7-creation/index.html', destination), 'utf8');
	const payload = study.match(/<script id="payload" type="application\/json">([\s\S]*?)<\/script>/);
	if (!payload) throw new Error('Missing M7 creation study data.');
	const { media } = JSON.parse(payload[1]);
	const template = readFileSync(new URL('../src/audit/index.html', import.meta.url), 'utf8');
	const html = template.replace(/audit-image:([\w-]+)/g, (_, name) => {
		const image = media[name];
		if (typeof image !== 'string' || !/^data:image\/(?:jpeg|png);base64,[A-Za-z0-9+/]+={0,2}$/.test(image)) {
			throw new Error(`Missing or invalid creation study image: ${name}.`);
		}
		return image;
	});
	writeFileSync(new URL('index.html', destination), html);
}

/** @returns {import('astro').AstroIntegration} */
export default function interfaceAudit() {
	return {
		name: 'neonink:interface-audit',
		hooks: {
			// Supply the same local URLs to Vite during development and production builds.
			'astro:config:setup': ({ config }) => {
				const readers = new URL('readers/', config.publicDir);
				mkdirSync(readers, { recursive: true });
				for (const id of ['aurora', 'porcelain', 'silver']) {
					const source = `${READER_COMMIT}:audit-cleanup/readers/${id}.webp`;
					let bytes;
					try {
						bytes = execFileSync('git', ['cat-file', 'blob', source], {
							cwd: fileURLToPath(new URL('../..', import.meta.url)),
						});
					} catch (cause) {
						throw new Error(`Cannot read ${source}. Run \`git fetch origin pr-assets\` before building.`, { cause });
					}
					writeFileSync(new URL(`${id}.webp`, readers), bytes);
				}
			},
			'astro:build:done': ({ dir, logger }) => {
				const destination = new URL('audit/', dir);
				mkdirSync(destination, { recursive: true });
				copyFileSync(new URL('../src/audit/archive.css', import.meta.url), new URL('archive.css', destination));
				// Standalone HTML bypasses Astro's CSS bundling. Use the same local fonts as the site.
				for (const font of FONTS) {
					copyFileSync(new URL(import.meta.resolve(font)), new URL(basename(font), destination));
				}
				for (const slug of REPORTS) {
					const report = new URL(`${slug}/`, destination);
					mkdirSync(report, { recursive: true });
					execFileSync('tar', ['-xf', '-', '-C', fileURLToPath(report)], { input: readSnapshot(slug) });
					if (!lstatSync(new URL('index.html', report), { throwIfNoEntry: false })?.isFile()) {
						throw new Error(`Missing /audit/${slug}/index.html in snapshot ${AUDIT_COMMIT}.`);
					}
				}
				writeIndex(destination);
				// Preserve individual image URLs from the original /audit/ and its social preview.
				const redirects = readdirSync(new URL('beta-1/', destination))
					.filter((file) => /\.(?:jpe?g|png)$/i.test(file))
					.map((file) => `/audit/${file} /audit/beta-1/${file} 301`);
				appendFileSync(new URL('_redirects', dir), `\n${redirects.join('\n')}\n`);
				logger.info(`Included ${REPORTS.length} reports at /audit/`);
			},
		},
	};
}
