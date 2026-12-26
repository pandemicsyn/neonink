/**
 * Client-side appearance state shared by every theme control on the page: the
 * header picker (docs and landing) and the landing page's theme gallery.
 *
 * Storage keys:
 * - `starlight-theme`: '' (follow the system), 'light' or 'dark'. Starlight's own key.
 * - `neonink-light`, `neonink-dark`: the chosen theme id for each appearance.
 */
import catalog from '../data/generated/themes.json' with { type: 'json' };

export type Appearance = 'light' | 'dark';
export type Mode = 'auto' | Appearance;

const MODE_KEY = 'starlight-theme';
const pickKey = (appearance: Appearance) => `neonink-${appearance}`;

const idsFor = (appearance: Appearance) =>
	catalog.themes.filter((t) => t.appearance === appearance).map((t) => t.id);

const pageChoices = new Map<string, string>();

function read(key: string): string | null {
	if (pageChoices.has(key)) return pageChoices.get(key)!;
	try {
		return localStorage.getItem(key);
	} catch {
		return null;
	}
}

function write(key: string, value: string): void {
	try {
		localStorage.setItem(key, value);
		pageChoices.delete(key);
	} catch {
		// A failed write can leave an older value readable in storage.
		pageChoices.set(key, value);
	}
}

const systemAppearance = (): Appearance =>
	matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark';

export function getMode(): Mode {
	const stored = read(MODE_KEY);
	return stored === 'light' || stored === 'dark' ? stored : 'auto';
}

export function getPick(appearance: Appearance): string {
	const stored = read(pickKey(appearance));
	return stored && idsFor(appearance).includes(stored) ? stored : catalog.defaults[appearance];
}

/** Applies stored state to <html> and refreshes every control on the page. */
export function apply(): void {
	const root = document.documentElement;
	const mode = getMode();
	root.dataset.theme = mode === 'auto' ? systemAppearance() : mode;
	root.dataset.light = getPick('light');
	root.dataset.dark = getPick('dark');

	const meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');
	if (meta) meta.content = getComputedStyle(root).getPropertyValue('--ni-window-background').trim();

	for (const input of document.querySelectorAll<HTMLInputElement>('input[data-ni-mode]')) {
		input.checked = input.value === mode;
	}
	for (const input of document.querySelectorAll<HTMLInputElement>('input[data-ni-pick]')) {
		input.checked = input.value === getPick(input.dataset.niPick as Appearance);
	}
	for (const button of document.querySelectorAll<HTMLButtonElement>('button[data-ni-try]')) {
		const appearance = button.dataset.niAppearance as Appearance;
		button.setAttribute('aria-pressed', String(button.dataset.niTry === getPick(appearance)));
	}
	document.dispatchEvent(new CustomEvent('neonink:theme'));
}

export function setMode(mode: Mode): void {
	write(MODE_KEY, mode === 'auto' ? '' : mode);
	apply();
}

export function setPick(appearance: Appearance, id: string): void {
	if (!idsFor(appearance).includes(id)) return;
	write(pickKey(appearance), id);
	apply();
}

/**
 * Picks a theme and makes sure it is the one on screen: choosing a dark theme
 * while the page is light switches the page to dark.
 */
export function tryTheme(appearance: Appearance, id: string): void {
	write(pickKey(appearance), id);
	if (document.documentElement.dataset.theme !== appearance) {
		write(MODE_KEY, appearance === systemAppearance() ? '' : appearance);
	}
	apply();
}

let listening = false;

/** Wires up controls once per page; safe to call from several components. */
export function init(): void {
	if (listening) return;
	listening = true;
	document.addEventListener('change', (event) => {
		const input = event.target;
		if (!(input instanceof HTMLInputElement)) return;
		if (input.dataset.niMode) setMode(input.value as Mode);
		else if (input.dataset.niPick) setPick(input.dataset.niPick as Appearance, input.value);
	});
	document.addEventListener('click', (event) => {
		const button = (event.target as Element | null)?.closest<HTMLButtonElement>('button[data-ni-try]');
		if (button) tryTheme(button.dataset.niAppearance as Appearance, button.dataset.niTry!);
	});
	matchMedia('(prefers-color-scheme: light)').addEventListener('change', () => {
		if (getMode() === 'auto') apply();
	});
	// Another tab changed the appearance.
	window.addEventListener('storage', (event) => {
		if (event.key === null) pageChoices.clear();
		else if (event.key === MODE_KEY || event.key.startsWith('neonink-')) pageChoices.delete(event.key);
		else return;
		apply();
	});
	apply();
}
