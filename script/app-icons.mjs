// On macOS run node script/app-icons.mjs after pnpm install in site/.
// Keep each mark within the macOS icon grid, including its optical padding.
import { createRequire } from 'node:module';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const sharp = createRequire(new URL('../site/package.json', import.meta.url))('sharp');
const output = fileURLToPath(new URL('../Sources/NeonInk/AppIcons/', import.meta.url));
const variants = {
	Neon: ['#302139', '#09081a', '#ffb8ed', '#ff199d', '#832aff', '#53faff'],
	Aurora: ['#172e55', '#060728', '#b5fffa', '#00efb0', '#2473ff', '#e56dff'],
	Ember: ['#49172b', '#1d071d', '#fff7a8', '#ffad0d', '#ff3420', '#ff5f9f'],
	Porcelain: ['#ffffff', '#bbc9ea', '#77edff', '#1470fe', '#151367', '#6463e4'],
	Silver: ['#414453', '#090a13', '#ffffff', '#bdc6d6', '#4a526e', '#f7faff'],
};

function artwork(name, [top, base, tip, mid, deep, edge]) {
	const drop = 'M512 194C560 293 727 442 727 607A215 215 0 1 1 297 607C297 442 464 293 512 194Z';
	const landscape = `
		<circle cx="551" cy="581" r="97" fill="#fffad6"/>
		<path d="M273 659L408 546L488 620L615 499L754 605V847H273Z" fill="#b1295c"/>
		<path d="M273 614L380 650L458 596L592 690L735 561V847H273Z" fill="#62144c"/>
		<path d="M276 709L418 684L492 725L668 628L762 662V847H276Z" fill="#2b0c33"/> `;
	const aurora = `
		<path d="M270 609Q450 715 562 521T750 456V180H270Z" fill="url(#veil)"/>
		<path d="M276 695L367 614L443 676L559 566L710 698L742 649V850H276Z" fill="#1c326d"/>
		<path d="M290 649L453 733L615 635L663 677L741 641V845H290Z" fill="#0b1137"/>
		<path d="M468 451h19l5-22 5 22h19l-19 5-5 22-5-22Z" fill="white"/> `;
	const swirl = `
		<path d="M282 636C392 770 674 569 584 358C798 595 754 842 512 842C407 842 300 767 282 636Z" fill="url(#curl)"/>
		<path d="M313 692C455 830 747 675 669 469Q856 843 512 838Q364 837 313 692Z" fill="url(#wave)"/> `;
	return `<svg width="1024" height="1024" viewBox="0 0 1024 1024" xmlns="http://www.w3.org/2000/svg">
	<defs>
		<linearGradient id="tile" x2=".25" y2="1"><stop stop-color="${top}"/><stop offset="1" stop-color="${base}"/></linearGradient>
		<linearGradient id="rim" x2="0" y2="1"><stop stop-color="white" stop-opacity=".47"/><stop offset=".5" stop-color="white" stop-opacity=".05"/><stop offset="1" stop-color="${edge}" stop-opacity=".38"/></linearGradient>
		<linearGradient id="ink" x1=".23" x2=".65" y2="1"><stop stop-color="${tip}"/><stop offset=".43" stop-color="${mid}"/><stop offset=".84" stop-color="${deep}"/><stop offset="1" stop-color="${edge}"/></linearGradient>
		<linearGradient id="curl" x1="1" y1="0" x2=".35" y2="1"><stop stop-color="${tip}"/><stop offset=".56" stop-color="${deep}"/><stop offset="1" stop-color="${edge}"/></linearGradient>
		<linearGradient id="wave" x1="1" y1=".1" x2=".33" y2=".94"><stop stop-color="${mid}"/><stop offset=".55" stop-color="${deep}"/><stop offset="1" stop-color="${edge}"/></linearGradient>
		<linearGradient id="veil" x2=".15" y2="1"><stop stop-color="${deep}"/><stop offset=".53" stop-color="${deep}" stop-opacity=".4"/><stop offset="1" stop-color="${tip}"/></linearGradient>
		<filter id="blur" x="-.6" y="-.6" width="2.2" height="2.2"><feGaussianBlur stdDeviation="45"/></filter>
		<filter id="shadow" x="-.2" y="-.2" width="1.4" height="1.4"><feGaussianBlur stdDeviation="13"/></filter>
		<clipPath id="mask"><path d="${drop}"/></clipPath>
		<path id="plate" d="M512 100C699 100 787 100 855 169S924 325 924 512S924 787 855 855S699 924 512 924S237 924 169 855S100 699 100 512S100 237 169 169S325 100 512 100Z"/>
	</defs>
	<use href="#plate" y="13" fill="black" opacity=".32" filter="url(#shadow)"/>
	<use href="#plate" fill="url(#tile)" stroke="url(#rim)" stroke-width="6"/>
	<path d="${drop}" fill="url(#ink)" opacity=".48" filter="url(#blur)"/>
	<path d="${drop}" fill="url(#ink)"/>
	<g clip-path="url(#mask)">
		${name === 'Aurora' ? aurora : name === 'Ember' ? landscape : swirl}
		<path d="M310 581Q314 470 514 206Q486 321 414 421T310 581Z" fill="white" opacity=".4"/>
		<path d="M347 620A163 163 0 0 0 463 762" stroke="white" opacity=".85" stroke-width="30" stroke-linecap="round" fill="none"/>
	</g>
	<path d="${drop}" fill="none" stroke="url(#rim)" stroke-width="7"/>
	</svg>`;
}

mkdirSync(output, { recursive: true });
const temp = mkdtempSync(join(tmpdir(), 'neon-ink-'));
try {
	for (const [name, colors] of Object.entries(variants)) {
		const icons = join(temp, name + '.iconset');
		mkdirSync(icons);
		const source = await sharp(Buffer.from(artwork(name, colors))).png().toBuffer();
		for (const size of [16, 32, 128, 256, 512]) {
			for (const scale of [1, 2]) {
				const suffix = scale === 2 ? '@2x' : '';
				await sharp(source).resize(size * scale).png().toFile(join(icons, `icon_${size}x${size}${suffix}.png`));
			}
		}
		execFileSync('iconutil', ['-c', 'icns', icons, '-o', join(output, name + '.icns')]);
	}
} finally {
	rmSync(temp, { recursive: true });
}
