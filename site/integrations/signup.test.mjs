import { test } from 'node:test';
import assert from 'node:assert/strict';
import worker from '../signup.mjs';

const allow = { limit: async () => ({ success: true }) };
const env = {
	SIGNUP_BUDGET: allow, RESEND_API_KEY: 'test',
	SIGNUPS: allow, RECIPIENTS: allow, ASSETS: { fetch: () => new Response('static') },
};
const email = 'delivered+mac@resend.dev';

async function post(action, payload, overrides = {}) {
	const body = JSON.stringify(payload);
	const request = new Request('https://neonink.app/api/onboarding/' + action, {
		method: 'POST', body, headers: { 'Content-Type': 'application/json', 'Content-Length': String(body.length) },
	});
	return (await worker.fetch(request, { ...env, ...overrides })).status;
}

test('single opt-in records consent and triggers the welcome automation', async t => {
	const api = t.mock.method(globalThis, 'fetch', async () => Response.json({ id: 'new' }));
	api.mock.mockImplementationOnce(async () => new Response(null, { status: 404 }));
	assert.equal(await post('signup', { email: ' ' + email.toUpperCase() }), 202);
	const calls = api.mock.calls.map(call => call.arguments);
	assert.deepEqual(calls.map(([url]) => url), [
		'https://api.resend.com/contacts/' + encodeURIComponent(email),
		'https://api.resend.com/contacts',
		'https://api.resend.com/events/send',
	]);
	assert.deepEqual(JSON.parse(calls[1][1].body), { email });
	const event = JSON.parse(calls[2][1].body);
	assert.equal(event.event, 'neonink.mac_updates_requested');
	assert.equal(event.contact_id, 'new');
	assert.equal(event.payload.source, 'mac-onboarding');
	assert.match(event.payload.consent, /new releases and major milestones/);
});

test('preserves global unsubscribes and skips existing members', async t => {
	const api = t.mock.method(globalThis, 'fetch', async () => Response.json({ id: 'old', unsubscribed: true }));
	assert.equal(await post('signup', { email }), 202);
	assert.equal(api.mock.callCount(), 1);
	api.mock.mockImplementationOnce(async () => Response.json({ id: 'old' }), api.mock.callCount());
	api.mock.mockImplementationOnce(async () => Response.json({ data: [{ id: '9fcc3cbe-9d22-492f-a999-a963101d7a29' }] }), 2);
	assert.equal(await post('signup', { email }), 202);
	assert.equal(api.mock.callCount(), 3);
});

test('existing contacts in other segments can subscribe and retry failed events', async t => {
	const api = t.mock.method(globalThis, 'fetch', async () => new Response(null, { status: 500 }));
	for (const status of [503, 202]) {
		api.mock.mockImplementationOnce(async () => Response.json({ id: 'old' }), api.mock.callCount());
		api.mock.mockImplementationOnce(async () => Response.json({ data: [{ id: 'other' }] }), api.mock.callCount() + 1);
		if (status === 202) api.mock.mockImplementationOnce(async () => Response.json({ id: 'event' }), api.mock.callCount() + 2);
		assert.equal(await post('signup', { email }), status);
	}
	assert.equal(api.mock.calls[5].arguments[0], 'https://api.resend.com/events/send');
});

test('rejects invalid input, missing configuration and rate limits before sending', async t => {
	const api = t.mock.method(globalThis, 'fetch', async () => new Response(null, { status: 500 }));
	for (const invalid of ['a@b', 'a,b@example.org', 'a@b.co\nCc: b@example.org', null]) {
		assert.equal(await post('signup', { email: invalid }), 400);
	}
	assert.equal(await post('signup', { email }, { RESEND_API_KEY: '' }), 503);
	for (const binding of ['SIGNUPS', 'RECIPIENTS', 'SIGNUP_BUDGET']) {
		assert.equal(await post('signup', { email }, { [binding]: { limit: async () => ({ success: false }) } }), 429);
	}
	assert.equal(api.mock.callCount(), 0);
	assert.equal(await post('signup', { email }), 503);
});

test('site and feed requests still go to static assets', async () => {
	for (const path of ['/', '/updates/appcast-arm64.xml', '/missing']) {
		const response = await worker.fetch(new Request('https://neonink.app' + path), env);
		assert.equal(await response.text(), 'static');
	}
});
