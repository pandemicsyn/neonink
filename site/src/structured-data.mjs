// @ts-check
import { breadcrumbs, getPage, REPO_URL } from './docs-meta.mjs';
import { site } from './social.mjs';

const SITE_URL = new URL('/', site).href;
const WEBSITE_ID = `${SITE_URL}#website`;
const APP_ID = `${SITE_URL}#app`;
const IMAGE_URL = new URL('/neon-ink-aurora.jpg', site).href;
const SCREENSHOT_URL = new URL('/readers/neon.webp', site).href;
const AUTHOR = { '@type': 'Person', name: 'Florian Hines' };

/**
 * Serializes a JSON-LD object safely for inline `<script type="application/ld+json">`.
 * @param {unknown} data
 */
export function serializeJsonLd(data) {
	return JSON.stringify(data).replace(/</g, '\\u003c');
}

/**
 * Schema.org structured data for the landing page.
 * @param {{ title: string; description: string; softwareVersion?: string | null }} options
 */
export function landingJsonLd({ title, description, softwareVersion }) {
	/** @type {Record<string, unknown>} */
	const app = {
		'@type': 'SoftwareApplication',
		'@id': APP_ID,
		name: 'Neon Ink',
		alternateName: 'Neon Ink for Mac',
		description,
		url: SITE_URL,
		downloadUrl: new URL('/download', site).href,
		releaseNotes: new URL('/releases/', site).href,
		operatingSystem: 'macOS 27 or later (Apple silicon)',
		applicationCategory: 'ProductivityApplication',
		image: IMAGE_URL,
		screenshot: SCREENSHOT_URL,
		license: `${REPO_URL}/blob/main/LICENSE`,
		sameAs: [REPO_URL],
		author: AUTHOR,
		offers: {
			'@type': 'Offer',
			price: '0',
			priceCurrency: 'USD',
		},
	};
	if (softwareVersion) app.softwareVersion = softwareVersion;

	return {
		'@context': 'https://schema.org',
		'@graph': [
			{
				'@type': 'WebSite',
				'@id': WEBSITE_ID,
				name: 'Neon Ink',
				url: SITE_URL,
				description,
				inLanguage: 'en',
			},
			app,
			{
				'@type': 'WebPage',
				'@id': `${SITE_URL}#webpage`,
				url: SITE_URL,
				name: title,
				description,
				inLanguage: 'en',
				isPartOf: { '@id': WEBSITE_ID },
				about: { '@id': APP_ID },
				primaryImageOfPage: {
					'@type': 'ImageObject',
					url: IMAGE_URL,
					width: 1200,
					height: 630,
				},
			},
		],
	};
}

/**
 * Schema.org structured data for a Starlight documentation page.
 * @param {{ route: string; title: string; description: string; lastUpdated?: string | null }} options
 */
export function docJsonLd({ route, title, description, lastUpdated }) {
	const url = new URL(`/${route}/`, site).href;
	const directory = !getPage(route).source;
	const comparison = route.startsWith('compare/');
	const trail = [
		{ label: 'Neon Ink', href: '/' },
		...breadcrumbs(route),
		{ label: title, href: url },
	];
	/** @type {Record<string, unknown>} */
	const article = {
		'@type': directory ? 'CollectionPage' : comparison ? 'Article' : 'TechArticle',
		'@id': `${url}#${directory ? 'webpage' : 'article'}`,
		[directory ? 'name' : 'headline']: title,
		description,
		url,
		inLanguage: 'en',
		image: IMAGE_URL,
		isPartOf: { '@id': WEBSITE_ID },
		about: { '@id': APP_ID },
		author: comparison ? { '@type': 'Organization', name: 'Neon Ink', url: SITE_URL } : AUTHOR,
	};
	if (lastUpdated) article.dateModified = lastUpdated;

	return {
		'@context': 'https://schema.org',
		'@graph': [
			article,
			{
				'@type': 'BreadcrumbList',
				itemListElement: trail.map(({ label, href }, index) => ({
					'@type': 'ListItem',
					position: index + 1,
					name: label,
					item: new URL(href, site).href,
				})),
			},
		],
	};
}
