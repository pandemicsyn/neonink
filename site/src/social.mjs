export const site = 'https://neonink.app';
const image = new URL('/neon-ink-aurora.jpg', site).href;
const alt = 'Neon Ink — For everything you write. And everything your agents write. Northern lights over a mountain range.';

// Starlight supplies the page-specific title, description and large card type.
export const socialImage = [
	{ property: 'og:image', content: image },
	{ property: 'og:image:type', content: 'image/jpeg' },
	{ property: 'og:image:width', content: '1200' },
	{ property: 'og:image:height', content: '630' },
	{ property: 'og:image:alt', content: alt },
	{ name: 'twitter:image', content: image },
	{ name: 'twitter:image:alt', content: alt },
];
