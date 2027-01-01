import { test } from 'node:test';
import assert from 'node:assert/strict';
import worker from '../signup.mjs';
import config from '../cloudflare.config.ts';

const env = {
	ASSETS: {
		fetch: async ({ url }) => url.endsWith('/clip.mp4')
			? new Response('0123456789', { headers: { 'Content-Type': 'video/mp4', ETag: '"v1"' } })
			: new Response('missing', { status: 404 }),
	},
};

async function get(headers = {}, path = '/clip.mp4') {
	const response = await worker.fetch(new Request('https://neonink.app' + path, { headers }), env);
	return [response.status, response.headers.get('Content-Range'), await response.text(), response];
}

test('sends video requests to the Worker', () => {
	assert.ok(config.worker.assets.runWorkerFirst.includes('/*.mp4'));
});

test('answers byte ranges for video', async () => {
	for (const [range, contentRange, body] of [
		['bytes=0-1', 'bytes 0-1/10', '01'],
		['bytes=4-', 'bytes 4-9/10', '456789'],
		['bytes=-3', 'bytes 7-9/10', '789'],
		['bytes=8-99', 'bytes 8-9/10', '89'],
	]) {
		const [status, sent, text, response] = await get({ Range: range });
		assert.deepEqual([status, sent, text], [206, contentRange, body]);
		assert.equal(response.headers.get('Content-Length'), String(body.length));
		assert.equal(response.headers.get('Content-Type'), 'video/mp4');
	}
	assert.deepEqual((await get({ Range: 'bytes=10-' })).slice(0, 3), [416, 'bytes */10', '']);
});

test('sends the whole video when a range is absent, unusable or out of date', async () => {
	for (const headers of [{}, { Range: 'bytes=5-2' }, { Range: 'bytes=-' }, { Range: 'bytes=0-1,4-5' }, { Range: 'bytes=0-1', 'If-Range': '"v0"' }]) {
		const [status, sent, text, response] = await get(headers);
		assert.deepEqual([status, sent, text], [200, null, '0123456789']);
		assert.equal(response.headers.get('Accept-Ranges'), 'bytes');
	}
	assert.equal((await get({ Range: 'bytes=0-1', 'If-Range': '"v1"' }))[0], 206);
	assert.equal((await get({ Range: 'bytes=0-1' }, '/missing.mp4'))[0], 404);
});
