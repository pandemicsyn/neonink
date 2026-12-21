// @ts-check
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

// Pin the reviewed report and original screenshots together on pr-assets.
const AUDIT = '1c1438f00c5b7357e2b713e8e1266d87d462c5e6:audits/beta-1';

function readSnapshot() {
	try {
		return execFileSync('git', ['archive', '--format=tar', AUDIT], {
			// git archive implicitly limits the tree to the current directory.
			cwd: fileURLToPath(new URL('../..', import.meta.url)),
			maxBuffer: 32 * 1024 * 1024,
		});
	} catch (cause) {
		throw new Error('Cannot read the interface audit. Run `git fetch origin pr-assets` before building.', { cause });
	}
}

/** @returns {import('astro').AstroIntegration} */
export default function interfaceAudit() {
	return {
		name: 'neonink:interface-audit',
		hooks: {
			'astro:build:done': ({ dir, logger }) => {
				const destination = new URL('audit/', dir);
				const archive = readSnapshot();
				mkdirSync(destination, { recursive: true });
				execFileSync('tar', ['-xf', '-', '-C', fileURLToPath(destination)], { input: archive });
				if (!existsSync(new URL('index.html', destination))) {
					throw new Error('Missing /audit/index.html in the snapshot.');
				}
				logger.info('Published the interface audit at /audit/');
			},
		},
	};
}
