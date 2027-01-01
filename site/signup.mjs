const segment = '9fcc3cbe-9d22-492f-a999-a963101d7a29'; // Neon Ink updates – Mac onboarding
const encoder = new TextEncoder();
const reply = status => new Response(null, { status, headers: { 'Cache-Control': 'no-store' } });

function resend(env, path, body) {
	return fetch('https://api.resend.com' + path, {
		method: body ? 'POST' : 'GET',
		headers: { Authorization: 'Bearer ' + env.RESEND_API_KEY, 'Content-Type': 'application/json' },
		body: JSON.stringify(body),
		signal: AbortSignal.timeout(4000),
	});
}

async function subscribe(env, email) {
	const existing = await resend(env, '/contacts/' + encodeURIComponent(email));
	let contact;
	if (existing.status === 404) {
		const created = await resend(env, '/contacts', { email });
		if (!created.ok) return reply(503);
		contact = await created.json();
	} else {
		if (!existing.ok) return reply(503);
		contact = await existing.json();
		// Keep opt-outs private on this public endpoint.
		if (contact.unsubscribed) return reply(202);
		const memberships = await resend(env, '/contacts/' + contact.id + '/segments?limit=100');
		if (!memberships.ok) return reply(503);
		const { data, has_more } = await memberships.json();
		if (data.some(item => item.id === segment)) return reply(202);
		if (has_more) return reply(503);
	}

	// Resend timestamps this event and runs the segment and welcome steps once.
	const result = await resend(env, '/events/send', {
		event: 'neonink.mac_updates_requested',
		contact_id: contact.id,
		payload: {
			source: 'mac-onboarding',
			consent: 'Get email updates — We’ll send occasional emails about new releases and major milestones.',
		},
	});
	return reply(result.ok ? 202 : 503);
}

// Static assets ignore Range. Safari on iPhone needs it to play video, and Chrome needs it to seek.
async function video(request, env) {
	const asset = await env.ASSETS.fetch(request);
	if (asset.status !== 200) return asset;
	const headers = new Headers(asset.headers);
	headers.set('Accept-Ranges', 'bytes');
	const [, first, last] = /^bytes=(\d*)-(\d*)$/.exec(request.headers.get('Range') ?? '') ?? [];
	const validator = request.headers.get('If-Range');
	const ignored = request.method !== 'GET' || !(first || last) || (first && last && Number(last) < Number(first))
		|| (validator && validator !== headers.get('ETag'));
	if (ignored) return new Response(asset.body, { headers });

	const data = await asset.arrayBuffer();
	const size = data.byteLength;
	const start = first ? Number(first) : Math.max(0, size - Number(last));
	const end = first && last ? Math.min(Number(last), size - 1) : size - 1;
	if (start >= size) {
		return new Response(null, { status: 416, headers: { 'Accept-Ranges': 'bytes', 'Content-Range': `bytes */${size}` } });
	}
	headers.set('Content-Range', `bytes ${start}-${end}/${size}`);
	headers.set('Content-Length', String(end - start + 1));
	return new Response(data.slice(start, end + 1), { status: 206, headers });
}

async function handle(request, env) {
	const { pathname } = new URL(request.url);
	if (pathname.endsWith('.mp4')) return video(request, env);
	if (pathname !== '/api/onboarding/signup') return env.ASSETS.fetch(request);
	if (request.method !== 'POST') return reply(405);
	if (!env.RESEND_API_KEY) return reply(503);
	if (request.headers.has('Origin')) return reply(403);
	if (request.headers.get('Content-Type')?.split(';')[0] !== 'application/json') return reply(415);
	if (Number(request.headers.get('Content-Length') ?? Infinity) > 1024) return reply(413);
	const ip = request.headers.get('CF-Connecting-IP');
	if (!(await env.SIGNUPS.limit({ key: ip || 'unknown' })).success) return reply(429);
	const body = await request.json().catch(() => null);
	const email = typeof body?.email === 'string' ? body.email.trim().toLowerCase() : '';
	if (email.length > 254 || !/^[a-z0-9_+'%-]+(?:\.[a-z0-9_+'%-]+)*@(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$/.test(email)) {
		return reply(400);
	}
	const digest = await crypto.subtle.digest('SHA-256', encoder.encode(email));
	const recipient = btoa(String.fromCharCode(...new Uint8Array(digest)));
	if (!(await env.RECIPIENTS.limit({ key: recipient })).success) return reply(429);
	if (!(await env.SIGNUP_BUDGET.limit({ key: 'mac' })).success) return reply(429);
	return subscribe(env, email);
}

export default {
	async fetch(request, env) {
		try {
			return await handle(request, env);
		} catch {
			return reply(503);
		}
	},
};
