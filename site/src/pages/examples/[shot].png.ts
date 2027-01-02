import { execFileSync } from 'node:child_process';
import type { APIRoute } from 'astro';

// Reuse the synthetic vault from pr-assets. Serve both images locally so
// opening a guide doesn't send the reader's request to an image host.
const snapshot = 'f609fc0a6f64c380565888a6cc2c1942d0f0b335:milestones/215/9eff7663ed';

export function getStaticPaths() {
	return ['vault-source', 'vault-read'].map((shot) => ({ params: { shot } }));
}

export const GET: APIRoute = ({ params }) => {
	const file = `${snapshot}/${params.shot}-crossing.png`;
	try {
		const image = execFileSync('git', ['show', file]);
		return new Response(new Uint8Array(image), { headers: { 'Content-Type': 'image/png' } });
	} catch (cause) {
		throw new Error(`Cannot read ${file}. Run \`git fetch origin pr-assets\` before building.`, { cause });
	}
};
