// Keep every sample in the file. Opening the file needs no build, server or network.
const root = document.documentElement;
const byId = id => document.getElementById(id);
const pages = [...document.querySelectorAll('.pages > article')];
const home = byId('home');
const heading = page => page.querySelector('h1');
const layout = document.querySelector('.layout');
const aside = document.querySelector('aside');
const disclosure = aside.querySelector('details');
const tools = document.querySelector('.tools');
const crumb = tools.querySelector('.crumb');
const input = tools.querySelector('input');
const matches = byId('matches');
const desktop = matchMedia('(min-width: 55.001rem)');
const theme = document.querySelector('.theme');
const system = matchMedia('(prefers-color-scheme: dark)');
const embedded = root.hasAttribute('data-inline');
let current;

function appearance(dark) {
  root.dataset.mode = dark ? 'dark' : 'light';
  theme.querySelector('use').setAttribute('href', dark ? '#sun' : '#moon');
  theme.title = dark ? 'Switch to light appearance' : 'Switch to dark appearance';
  theme.setAttribute('aria-label', theme.title);
}
if (!embedded) {
  theme.hidden = false;
  appearance(system.matches);
  theme.addEventListener('click', () => appearance(root.dataset.mode !== 'dark'));
  system.addEventListener('change', e => appearance(e.matches));
}

const groups = [...document.querySelectorAll('#all section')].map(section => ({
  name: section.querySelector('h2').textContent,
  links: [...section.querySelectorAll('a')].map(a => [a.textContent, a.getAttribute('href')]),
}));
groups.push({name: 'Compare', links: [
  ['Compare note apps', '#compare'],
  ['Neon Ink vs Bear', '#vs-bear'],
  ['Neon Ink vs Obsidian', '#vs-obsidian'],
]});
const groupFor = page => groups.find(group => group.links.some(([, href]) => href === '#' + page.id));

function showRelated(group) {
  aside.hidden = !group;
  if (!group) return;
  const title = document.createElement('h2');
  title.textContent = group.name;
  const nav = aside.querySelector('nav');
  nav.replaceChildren(title);
  for (const [name, href] of group.links) {
    const link = document.createElement('a');
    link.textContent = name;
    link.setAttribute('href', href);
    if (href === '#' + current.id) link.setAttribute('aria-current', 'page');
    nav.append(link);
  }
  disclosure.open = desktop.matches;
  disclosure.querySelector('summary').textContent = group.name === 'Compare' ? 'Comparisons' : group.name;
}
desktop.addEventListener('change', e => { disclosure.open = e.matches; });

function navigate(page, focus = true) {
  current = page;
  const compare = page.dataset.path.startsWith('/compare/');
  for (const item of pages) item.hidden = item !== page;
  document.title = heading(page).textContent + ' · Layout study';
  const tab = compare ? 'compare-tab' : page.id === 'install' ? 'install-tab' : 'docs-tab';
  document.querySelector('.bar nav [aria-current]')?.removeAttribute('aria-current');
  byId(tab).setAttribute('aria-current', 'location');
  if (current === home) heading(home).after(tools, matches);
  else layout.before(tools, matches);
  crumb.textContent = current.id === 'all' ? 'Docs home' : 'All guides';
  crumb.href = current.id === 'all' ? '#home' : '#all';
  crumb.hidden = current === home || compare;
  showRelated(current.id === 'compare' ? null : groupFor(current));
  input.value = '';
  filter();
  if (focus) {
    heading(page).tabIndex = -1;
    heading(page).focus({ preventScroll: true });
    if (!embedded) window.scrollTo(0, 0);
  }
}

const normalize = text => text.toLowerCase().replace(/[’']/g, '').split(/[^a-z0-9]+/).filter(Boolean);
// Use task headings for lookup. A directory's links shouldn't outrank the pages they lead to.
const topics = page => page.dataset.path.startsWith('/compare/') ? [] :
  Array.from(page.querySelectorAll('h2, dt'), el => el.textContent);
const index = pages.filter(page => page.dataset.terms).map(page => ({
  page,
  title: heading(page).textContent,
  words: normalize(heading(page).textContent),
  terms: normalize([page.dataset.terms, ...topics(page)].join(' ')),
  body: normalize(page.textContent),
  section: groupFor(page).name,
}));
function filter() {
  const query = normalize(input.value);
  const active = query.length > 0;
  for (const child of home.children) {
    if (![tools, matches, heading(home)].includes(child)) child.hidden = active;
  }
  layout.hidden = active && current !== home;
  matches.hidden = !active;
  heading(matches).hidden = current === home;
  if (!active) return;
  const rows = index.map(item => {
    let score = 0;
    for (const q of query) {
      if (item.words.some(w => w.startsWith(q))) score += 6;
      else if (item.terms.some(w => w.startsWith(q))) score += 4;
      else if (item.body.some(w => w.startsWith(q))) score++;
      else return null;
    }
    return { ...item, score };
  }).filter(Boolean).sort((a, b) => b.score - a.score);
  const list = matches.querySelector('ul');
  list.replaceChildren();
  matches.querySelector('h2').textContent = rows.length ? (rows.length === 1 ? '1 result' : rows.length + ' results') :
    'No matching guides. Try “vault” or “save”.';
  for (const row of rows) {
    const a = document.createElement('a');
    a.href = '#' + row.page.id;
    a.textContent = row.title;
    const section = document.createElement('span');
    section.textContent = row.section;
    a.append(section);
    const li = document.createElement('li');
    li.append(a);
    list.append(li);
  }
}
tools.querySelector('.search').hidden = false;
input.addEventListener('input', filter);
matches.querySelector('button').addEventListener('click', () => { input.value = ''; filter(); input.focus(); });
document.addEventListener('keydown', event => {
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    event.preventDefault();
    input.focus();
    input.select();
  } else if (event.key === 'Escape' && input.value) {
    event.preventDefault();
    input.value = '';
    filter();
    input.focus();
  } else if (event.key === 'Enter' && event.target === input && !matches.hidden) {
    event.preventDefault();
    matches.querySelector('a')?.click();
  }
});
function destination(hash) {
  return pages.find(page => '#' + page.id === hash);
}
document.addEventListener('click', event => {
  const link = event.target.closest('a[href^="#"]');
  if (!link || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
  const target = destination(link.hash);
  if (!target) return;
  event.preventDefault();
  if (!embedded && location.hash !== link.hash) history.pushState(null, '', link.hash);
  navigate(target);
});
window.addEventListener('hashchange', () => {
  if (location.hash === '#content') return;
  navigate(destination(location.hash) || home);
});
navigate(destination(location.hash) || home, Boolean(location.hash));
