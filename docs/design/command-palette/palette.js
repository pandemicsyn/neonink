// Local interaction study. The notes, replies, transcript, preferences and changes
// below are illustrative. Nothing is persisted or sent to a service.
'use strict';
const $ = (id) => document.getElementById(id);
const esc = (s) =>
  String(s)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
const paths = {
  find: 'M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0M15 15l6 6',
  paper: 'M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9zM14 3v6h6M8 13h8m-8 4h6',
  ask: 'M8 18H5a3 3 0 0 1-3-3V6a3 3 0 0 1 3-3h14a3 3 0 0 1 3 3v9a3 3 0 0 1-3 3h-6l-5 4zM7 8h10M7 12h6',
  sound: 'M3 10v4m4-9v14m5-17v20m5-16v12m4-9v6',
  mic: 'M9 5a3 3 0 0 1 6 0v6a3 3 0 0 1-6 0zM5 10v1a7 7 0 0 0 14 0v-1M12 18v4m-3 0h6',
  pen: 'M4 16 17 3a2 2 0 0 1 3 3L7 19l-5 2zM14.5 5.5l4 4M13 20h8',
  redo: 'M4 10a8.5 8.5 0 1 1 .5 6M4 4v6h6',
  tune: 'M3 6h3m4 0h11M3 12h11m4 0h3M3 18h5m4 0h9M10 6a2 2 0 1 1-4 0 2 2 0 0 1 4 0m8 6a2 2 0 1 1-4 0 2 2 0 0 1 4 0m-6 6a2 2 0 1 1-4 0 2 2 0 0 1 4 0',
  recent: 'M4 9a8.5 8.5 0 1 1 0 6M4 4v5h5m3-2v5l3 2',
  globe: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0M12 2c-5 6-5 14 0 20 5-6 5-14 0-20M2 12h20',
  menu: 'M4 3.5h16a2 2 0 0 1 2 2v13a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-13a2 2 0 0 1 2-2M9 4v16M5 8h1m-1 4h1',
  pane: 'M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2M15 4v16',
  l: 'm15 5-7 7 7 7',
  r: 'm9 5 7 7-7 7',
  down: 'm5 9 7 7 7-7',
  close: 'M6 6l12 12M6 18 18 6',
  right: 'M4 12h16m-7-7 7 7-7 7',
  arrow: 'M12 20V4M5 11l7-7 7 7',
  go: 'M5 19 19 5H7m12 0v12',
  enter: 'M21 5v8a2 2 0 0 1-2 2H4m5-5-5 5 5 5',
  check: 'M4 12l5 5L20 6',
  add: 'M4 12h16M12 4v16',
  favorite: 'M12 2.5 15 9l7 .8-5 5 1.1 7-6.1-3.4-6.1 3.4L7 14.8 2 9.8 9 9z',
  folder: 'M2 7a2 2 0 0 1 2-2h5l2 2h9a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2z',
  books: 'M3 4h4v16H3zm7 1h3v15h-3zm5-1 3-.6 3.5 16-3 .6z',
  inbox: 'M2 13 6 5h12l4 8v6H2zM2 13h6l2 3h4l2-3h6',
  change: 'M3 7h16l-4-4m4 4-4 4M21 17H5l4 4m-4-4 4-4',
  link: 'M10 13a4 4 0 0 0 6 .5l4-4a4 4 0 0 0-5.5-5.6L12 6.3M14 11a4 4 0 0 0-6-.5l-4 4A4 4 0 0 0 9.5 20l2.5-2.5',
  list: 'M3 6l1.5 1.5L7 4M10 6h11M3 12l1.5 1.5L7 10m3 2h11M3 18l1.5 1.5L7 16m3 2h11',
  heading: 'M8 3 5 21M18 3l-3 18M3 9h19M2 15h19',
  type: 'M3 18 9 4l6 14M5 14h8m8 4v-5c0-4-6-3-6 0m6 1h-3c-4 0-4 6 0 5l3-2',
  short: 'M4 5h16M4 10h11M4 15h14M4 20h8',
  quote: 'M4 6h6v6q0 5-6 6l2-6H4zm11 0h6v6q0 5-6 6l2-6h-2z',
  write: 'M12 4H5a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-7M10 11 19 2l3 3-9 9-4 1z',
  suggest: 'M3 5h18M3 11h11M3 17h7m4 0h7m-3-3 3 3-3 3',
  cloud: 'M7 17A5 5 0 0 1 5 7a7 7 0 0 1 13 1 4.5 4.5 0 0 1 0 9M12 12v10m-3-3 3 3 3-3',
  theme: 'M12 2a10 10 0 0 0 0 20c4 0 1-4 2-6 2-3 8 .5 8-5a10 10 0 0 0-10-9zM7 11v.2m3-4v.2m5 .1v.2M18 11v.2',
  lock: 'M6 10h12a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2zM7 10V7a5 5 0 0 1 10 0v3m-5 4v3',
  usage: 'M5 20V9m7 11V4m7 16v-7',
  agent:
    'M8 8a6 6 0 0 0 0 8m8-8a6 6 0 0 1 0 8M5 5a10 10 0 0 0 0 14M19 5a10 10 0 0 1 0 14m-5-7a2 2 0 1 1-4 0 2 2 0 0 1 4 0',
  bookmark: 'M6 3h12v18l-6-4-6 4z',
  pin: 'M5 5 19 19M15 5l4 4M3 21l8-8m-3 3L5 8l9-3 2-3 6 6-3 2-3 9z',
  later: 'M4 4v16M9 4l10 8-10 8z',
  play: 'M6 4v16l14-8z',
  square: 'M6 6h12v12H6z',
  dots: 'M5 12h.1m6.8 0h.1m6.8 0h.1',
  open: 'M11 5H5a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-6M11 13 21 3H13m8 0v8',
};
const ic = (name, cls = '') =>
  `<svg viewBox="0 0 24 24" class="${cls}" aria-hidden="true"><path d="${paths[name]}"/></svg>`;
const key = (s) => `<kbd>${s}</kbd>`;
const button = (cmd, body, cls = '', tip = '', attrs = '') =>
  `<button type="button" class="${cls}" data-do="${esc(cmd)}" ${tip ? 'title="' + esc(tip) + '" aria-label="' + esc(tip) + '"' : ''} ${attrs}>${body}</button>`;
const iconBtn = (cmd, name, tip, cls = '') => button(cmd, ic(name), 'bare ' + cls, tip);
const spacer = '<span class="space"></span>';
const skins = { Neon: '#ff77c8', Midnight: '#75b0ff', Aurora: '#58eac6', Paper: '#f9f9fa' };
const tabs = {
  quick: [
    'Quick Open',
    'find',
    'One result, more options.',
    'Return opens a note as usual. Press <b>→</b> on a result to link it here, add a thought or inspect a change without leaving the paragraph.',
    'Keep the list short. As you type, let the query bring less common tools into view. Try “voice”, “set text to 20 pt” or “open settings”.',
    [
      ['dupes', 'Two Auroras', 'paper'],
      ['target', 'Link a note', 'link'],
      ['suggest', 'Suggest a line', 'suggest'],
      ['commands', 'All actions', 'tune'],
    ],
  ],
  passage: [
    'Selection',
    'pen',
    'Work on these words.',
    'With text selected, the palette sits below it. Try a checklist or ask for a tighter sentence. You see the proposed change in place before replacing anything.',
    'An edit here would use only the selection and your request. Search stays a click away if you were actually going somewhere else.',
    [
      ['checklist', 'Make a checklist', 'list'],
      ['shorten', 'Shorten', 'short'],
      ['sayEdit', 'Speak an edit', 'mic'],
      ['suggest', 'At the cursor', 'suggest'],
    ],
  ],
  voice: [
    'Voice',
    'sound',
    'Talk now. File it later.',
    'Speak while the thought is fresh. Pick the destination after you finish. Send a transcript for formatting or keep the original words entirely on your Mac.',
    'Do this often? Save the format and destination as a command. The next recording still needs your say before anything is sent or saved.',
    [
      ['replay', 'Replay sample', 'play'],
      ['pack', 'Make a checklist', 'list'],
      ['choosePlace', 'Change destination', 'folder'],
      ['local', 'Keep it local', 'lock'],
      ['recipe', 'Save a command', 'bookmark'],
    ],
  ],
  ask: [
    'Ask',
    'ask',
    'Ask across your notes.',
    'Look up a detail buried in two files. Check which excerpts would go to Codex, open a citation, then ask a follow-up or bring the answer back into your note with its links.',
    'Start with a short answer. A longer conversation belongs beside the note. Missing evidence should be easy to spot.',
    [
      ['query', 'Choose sources', 'books'],
      ['follow', 'Ask a follow-up', 'ask'],
      ['unknown', 'Missing evidence', 'find'],
      ['citation', 'Check a source', 'quote'],
    ],
  ],
  settings: [
    'Settings',
    'tune',
    'Change it where you see it.',
    'Try a theme or adjust text size against the paragraph you’re reading. Escape restores your previous choice. Apply keeps it in the demo until you reset.',
    'Try “where do I change dictation?” to jump to Writing. “Agent access” goes straight to the list of shared folders. For a temporary change, try Proofread.',
    [
      ['theme', 'Try a theme', 'theme'],
      ['size', 'Text size', 'type'],
      ['auto', 'Autocomplete', 'suggest'],
      ['access', 'Agent access', 'lock'],
      ['proof', 'Proofread', 'books'],
    ],
  ],
  changes: [
    'Catch up',
    'recent',
    'See what changed.',
    'Take a quick look at the exact edit an agent made. Open the changed passage when you’re ready to review it, or press Escape to keep writing.',
    'The excerpt comes from saved versions. Looking at the change leaves its Inbox request, comments and approval untouched.',
    [
      ['change0', 'Shoot plan', 'paper'],
      ['change1', 'Exposure log', 'paper'],
      ['changed', 'Newer edit', 'change'],
      ['inspect', 'Open passage', 'go'],
    ],
  ],
};
const FILES = {
  night: {
    title: 'Aurora',
    heading: 'Chasing the aurora',
    dir: 'Field Notes / Iceland',
    intro: 'By midnight, a ribbon of green light curved over the ridge. We switched off our headlamps.',
  },
  plan: {
    title: 'Shoot plan',
    heading: 'One night, two peaks',
    dir: 'Field Notes / Iceland',
    intro: 'From the south shore, the two peaks frame a low pass. At midnight the aurora crossed that gap.',
  },
  journal: {
    title: 'Aurora',
    dir: 'Journal / January',
    intro:
      'The camera saw the green first. When I looked up again, it stretched from one side of the valley to the other.',
  },
  log: {
    title: 'Exposure log',
    dir: 'Field Notes / Iceland',
    intro: 'Frame 17 caught both green folds. A second later the sky went dark.',
  },
  lagoon: {
    title: 'Lagoon',
    dir: 'Field Notes / Iceland',
    intro:
      'The ice turned blue before the sky did. I set the tripod low enough to catch a second ridge in the reflection.',
  },
  stack: {
    title: 'Packing list',
    dir: 'Field Notes / Iceland',
    intro: 'The black camera bag goes in the cabin. Leave room for a second pair of gloves.',
  },
  settings: {
    title: 'Settings',
    dir: 'Studio / Camera',
    intro: 'For the second body, keep the custom presets on C1.',
  },
  voice: {
    title: 'Voice',
    dir: 'Studio / Field recordings',
    intro: 'Record a minute of wind for the opening titles.',
  },
  cloud: {
    title: 'Winter light',
    dir: 'Archive / Norway',
    intro: 'At the bend in the road, the snow took on the color of the sea.',
    cloud: true,
  },
};
const original = 'Before we go, charge the batteries, pack the 20 mm lens and check the tide at eight.';
function nextLine() {
  const lines = {
    night: ' A moment later, the water caught the same green arc.',
    plan: ' We kept both ridges in the frame.',
    log: ' At five seconds the stars had already started to trail.',
    lagoon: ' A gust of wind broke the reflection.',
    stack: ' Keep the charged batteries in a warm pocket.',
    settings: ' Save a second preset for long exposures.',
    voice: ' Listen back before we leave.',
  };
  const line = lines[chapter] || ' I’ll add a few more details in the morning.';
  return notes[chapter].intro.endsWith(line) ? ' There’s still time for one more shot.' : line;
}
const transcript =
  'Tomorrow, set the alarm for four thirty. Pack the spare battery and text Liv when we reach the lagoon.';
const question = 'Which frame did we pick, and what were the settings?';
const follow = 'Why didn’t we use frame 18?';
const missing = 'How much did the lens cost?';
const has = (obj, k) => Object.hasOwn(obj, k);
let shortcuts;
let notes,
  settings,
  view,
  stack,
  scene,
  picks,
  cursor,
  undo,
  notice,
  playing,
  chat,
  excerpts,
  chapter,
  preview,
  layout;
const layouts = {
  list: ['List', 'The fastest familiar route. Results leave room for names and paths.'],
  peek: ['Preview', 'Compare similar notes before opening one. Only local files get a preview.'],
  line: ['One line', 'Keep the page visible. Use ↑ and ↓ to cycle through matches.'],
};
function reset() {
  notes = structuredClone(FILES);
  layout = 'peek';
  shortcuts = [];
  settings = { skin: 'Neon', size: 16, paused: {} };
  chapter = 'night';
  chat = [];
  excerpts = [true, true];
  undo = null;
  notes.night.passage = original;
  start('quick');
}
function make(kind, extras = {}) {
  return { kind, q: '', index: 0, ...extras };
}
function start(name, state) {
  scene = name;
  stack = [];
  notice = '';
  undo = null;
  preview = null;
  chapter = 'night';
  view = state || defaultPage(name);
  render();
}
function defaultPage(name) {
  switch (name) {
    case 'passage':
      return make('passage');
    case 'voice':
      return make('voice', { format: 'raw', dest: 'plan', text: transcript });
    case 'ask':
      return make('ask', { q: question });
    case 'settings':
      return make('settings');
    case 'changes':
      return make('changes', { idx: 0 });
    default:
      return make('quick');
  }
}
function push(kind, extras = {}) {
  stack.push({ ...view, scene });
  view = make(kind, extras);
  notice = '';
  preview = null;
  render();
}
function cross(name, extras = {}) {
  stack.push({ ...view, scene });
  scene = name;
  view = { ...defaultPage(name), ...extras };
  notice = '';
  preview = null;
  render();
}
function back() {
  preview = null;
  if (stack.length) {
    view = stack.pop();
    scene = view.scene;
    render();
  } else if (view.kind === 'reader') openQuick();
  else finish();
}
function openQuick(q = '') {
  scene = 'quick';
  stack = [];
  view = make('quick', { q });
  notice = '';
  preview = null;
  render();
}
function finish(msg = '', revert = null, extras = {}) {
  preview = null;
  stack = [];
  view = make('reader', extras);
  notice = msg;
  undo = revert;
  render();
}
function showTab() {
  $('scenes').innerHTML = Object.entries(tabs)
    .map(([id, [name, icon]]) =>
      button('tab:' + id, ic(icon) + name, '', '', 'aria-pressed="' + (scene === id) + '"')
    )
    .join('');
  $('themes').innerHTML =
    `<span class="dot" style="--swatch:${skins[settings.skin]}"></span>${settings.skin}${ic('down')}<select id="skin" aria-label="Mockup theme">${Object.keys(
      skins
    )
      .map((s) => `<option ${s === settings.skin ? 'selected' : ''}>${s}</option>`)
      .join('')}</select>`;
  $('reset').innerHTML = ic('redo');
  const [, , head, copy, sub, tries] = tabs[scene];
  $('trials').innerHTML =
    '<span class="try">Try</span>' +
    tries.map(([id, label, icon]) => button('try:' + id, ic(icon) + label)).join('');
  $('layouts').hidden = scene !== 'quick';
  if (scene === 'quick')
    $('layouts').innerHTML =
      '<div class="compareLayouts">' +
      Object.entries(layouts)
        .map(([k, [label]]) => button('layout:' + k, label, '', '', 'aria-pressed="' + (layout === k) + '"'))
        .join('') +
      '</div><span>' +
      layouts[layout][1] +
      '</span>';
  $('headline').textContent = head;
  $('rationale').innerHTML = `<p>${copy}</p><p>${sub}</p>`;
}
const label = (id) => notes[id].title + '.md';
const path = (id) => notes[id].dir.replaceAll(' / ', ' › ') + ' › ' + label(id);
const skin = () => preview?.skin || settings.skin;
function tint() {
  const temporary = ['proof', 'proofReading'].includes(view.kind);
  $('mac').toggleAttribute('data-proof', temporary);
  $('mac').dataset.skin = temporary ? 'Paper' : skin();
  $('mac').style.setProperty('--reading', (temporary ? 19 : preview?.size || settings.size) + 'px');
}

// The same reader sits behind each idea. Only sample notes can change.
function behind() {
  const n = notes[chapter],
    k = view.kind;
  const focusing = ['passage', 'edit', 'spoken', 'helpResearch'].includes(k);
  const latest = k === 'reader' && view.passage;
  const sliding = ['size', 'theme', 'proof', 'proofReading'].includes(k);
  const heading = n.heading || n.title;
  const active = chapter === 'night' && (focusing || latest);
  const hot = active ? 'selection' : '';
  const selection = `<p id="excerpt"><span class="${hot} entry">${esc(n.passage || original)}</span></p>`;
  const example = `<div class="art" role="img" aria-label="Northern lights over a mountain ridge"></div>`;
  let prose = `<h2>${esc(heading)}</h2>`;
  if (view.section) {
    const piece = {
      'Blue hour': n.intro,
      'Before sunrise': n.passage,
      'Camera settings': '20 mm at f/1.8, 3 s, ISO 1600. The two green folds are still separate.',
    };
    prose += `<h3 class="accent">${esc(view.section)}</h3><p class="entry">${esc(piece[view.section] || n.intro)}</p>`;
  } else if (view.matchText) {
    prose += `<p class="entry"><span class="selection">${esc(view.matchText)}</span></p>`;
  } else if (view.evidence) {
    prose += `<h3>${esc(view.evidence.section)}</h3><p><span class="selection">${esc(view.evidence.text)}</span></p>`;
  } else if (view.diff != null) {
    const rev = diffs[view.diff];
    prose += `<p>${esc(n.intro)}</p><h3>${rev.heading}</h3><p><span class="selection">${rev.after}${view.refreshed ? ' Print a small proof before Friday.' : ''}</span></p><div class="inboxNote">${ic('inbox')}Still in Inbox. Open Review to make a decision.</div>`;
  } else if (active) {
    prose += `<h3>Before sunrise</h3>${selection}${example}<p>${esc(n.intro)}</p>`;
  } else if (view.ghost || view.doneLine) {
    prose +=
      (chapter === 'night' ? example + '<h3>Blue hour</h3>' : '') +
      `<p>${esc(n.intro)}${view.ghost ? `<span class="ghost">${nextLine()}</span>` : ''}</p>`;
  } else if (sliding && chapter === 'night' && !$('mac').hasAttribute('data-proof')) {
    prose += `<p>${esc(n.intro)}</p>${example}<h3>Camera settings</h3><p>At three seconds, the two folds of light were still separate.</p>`;
  } else {
    if (n.ref) prose += `<p>See <span class="link">${esc(n.ref)}</span> for the next shoot.</p>`;
    if (chapter === 'night') prose += example + '<h3>Blue hour</h3>';
    prose += `<p>${esc(n.intro)}</p>`;
    if (chapter === 'night') prose += '<h3>Before sunrise</h3>' + selection;
    if (chapter === 'plan') prose += '<h3>Compare the frames</h3><p>' + diffs[0].after + '</p>';
    if (chapter === 'log') prose += '<h3>Test frames</h3><p>' + quotes[1].text + '</p>';
    if (n.added) prose += `<p class="entry selection">${esc(n.added)}</p>`;
  }
  const side = [
    ['books', 'All Libraries'],
    ['find', 'Search text'],
    ['favorite', 'Favorites'],
    ['inbox', 'Inbox', '2'],
    ['recent', 'Changes'],
  ];
  const row = ([sym, title, digit], sel = false) =>
    `<div class="line ${sel ? 'chosen' : ''}">${ic(sym)}${title}${digit ? '<small>' + digit + '</small>' : ''}</div>`;
  const shelf = `<div class="sidenav" aria-hidden="true">${side.map((s) => row(s)).join('')}<h3>Libraries</h3>${['Field Notes', 'Journal', 'Studio', 'Archive'].map((s) => row(['folder', s], n.dir.startsWith(s))).join('')}${spacer}${row(['theme', 'Appearance'])}</div>`;
  $('reader').innerHTML = `<div class="bar"><div class="lights" aria-hidden="true"><i></i><i></i><i></i></div>
    <span class="line hide-small">${ic('menu')}${ic('l')}${ic('r')}</span>
    <div class="title"><strong>${esc(label(chapter))}</strong><small>${esc(n.dir.replaceAll(' / ', ' › '))}</small></div>
    ${spacer}${k === 'reader' ? button('quick', '⌘K', 'btn', 'Quick Open (⌘K)') : ''}
    <span class="line tool hide-small">${view.diff != null ? 'Read' : 'Live'} ${ic('down', 'mini')} ${ic('ask')} ${ic('pane')}</span></div>
    <div class="work">${shelf}<div class="readerpage"><div class="doc">${prose}</div></div></div>`;
  $('reader').className = focusing
    ? 'passageBg'
    : sliding
      ? 'sliding'
      : k === 'reader'
        ? ''
        : scene === 'voice'
          ? 'captureBg'
          : k === 'pinned'
            ? 'pinnedBg'
            : k === 'quick' && layout === 'line'
              ? 'minimal'
              : 'misted';
  $('layer').className = $('reader').className === 'misted' ? 'draped' : $('reader').className;
}
function cap(title, icon, ext = '', previous = 'back') {
  return `<div class="cap">${previous ? iconBtn(previous, 'l', 'Back', 'leading') : ''}${ic(icon, 'cicon')}<strong>${esc(title)}</strong>${spacer}${ext}${iconBtn('dismiss', 'close', 'Close palette (Escape)')}</div>`;
}
const base = (contents) => `<div class="base">${contents}</div>`;
const sheet = (contents, cls = '') =>
  `<section class="sheet ${cls}" aria-label="${tabs[scene][0]}">${contents}</section>`;
function field(ph, icon = 'find', trail = '', backArrow = false) {
  return `<div class="field">${backArrow ? iconBtn('back', 'l', 'Back', 'searchBack') : ic(icon)}
  <input id="query" aria-label="${esc(ph)}" type="text" role="combobox" aria-controls="choices" aria-expanded="true" aria-autocomplete="list" placeholder="${esc(ph)}" value="${esc(view.q)}" autocomplete="off" spellcheck="false">
  <span id="erase"></span>${trail}</div>`;
}
// Local synonyms. Looking for a setting never invokes the writing service.
function sizeRequest(q) {
  const target = q.match(
    /^(?:(?:set|make|change) )?(?:my |the )?(?:(?:text|font|type)(?: size)? (?:to )?)?(\d{2})(?: ?pt| points?)?$/i
  );
  if (target && +target[1] >= 13 && +target[1] <= 24) return +target[1];
  if (
    /^(?:(?:make|increase|decrease) )?(?:the |my )?(?:text|font|type|words) (?:a little )?(?:larger|smaller|bigger)$|^(?:bigger|larger|smaller) (?:font|type|text)$/i.test(
      q
    )
  )
    return Math.max(13, Math.min(settings.size + (/smaller/i.test(q) ? -1 : 1), 24));
}
function themeRequest(q) {
  const name = q
    .toLowerCase()
    .replace(/^(switch to |set |use |try |change )(the )?(theme to )?/, '')
    .replace(/ theme$/, '');
  return Object.keys(skins).find((s) => s.toLowerCase() === name);
}
function terms(query) {
  const q = query.toLowerCase().replace(/\?$/, '').trim();
  if (/^(go to |take me to |open |show |search )(my )?(preferences|settings)$/.test(q)) return 'settings';
  if (/^(why|where).*(suggestion|autocomplete)/.test(q)) return 'explain suggestions';
  if (sizeRequest(q) != null) return 'text size';
  if (themeRequest(q)) return 'theme';
  if (/^(where|how) (do|can) i (change|find|set up|edit|configure) /.test(q))
    return q.replace(/^(where|how) (do|can) i (change|find|set up|edit|configure) (my |the )?/, '');
  if (/^(set |change |use )?(dark|light) mode$/.test(q)) return 'theme';
  if (/^(pause|stop|resume|disable|enable|turn off|turn on) (ai )?(autocomplete|suggestions)/.test(q))
    return 'autocomplete';
  if (/^(access for agents|sharing|permissions|agent permissions|agent access)$/.test(q)) return 'permissions';
  return q.replace(
    /^(go to |take me to |open )?(writing|agents|privacy|research|usage|reading|appearance) settings$/,
    '$2 settings'
  );
}
const match = (str, q) =>
  q
    .trim()
    .toLowerCase()
    .split(/\s+/)
    .every((t) => str.toLowerCase().includes(t));
const item = (id, name, icon, more = {}) => ({ id, name, icon, ...more });
const mainActions = () => [
  item('voice', 'Write by Voice', 'sound', {
    key: '⌃⇧D',
    alias: 'speak talk mic voice smart dictation format transcript record',
  }),
  item('ask', 'Ask my notes…', 'ask', { alias: 'question chat ask codex ai answer' }),
  item('history', 'Catch up on changes', 'recent', {
    alias: 'agent review inbox updated changed difference compare since last read',
    tip: '2 edits',
  }),
  item('settings', 'Settings…', 'tune', { key: '⌘,', alias: 'preferences options settings config customize' }),
  item('suggest', 'Suggest the next line', 'suggest', {
    alias: 'agent autocomplete finish continue writing inline suggestion complete',
  }),
  item('passage', 'Edit selected text…', 'pen', {
    alias: 'passage rewrite summarize move paragraph checklist selection edit',
    tip: 'Example',
  }),
  item('localVoice', 'Dictate on This Mac', 'mic', {
    key: '⌃⇧E',
    alias: 'offline dictate no agent transcript private',
  }),
  item('headings', 'Jump to a heading…', 'heading', { alias: 'outline headings sections jump go to' }),
  item('create', 'New note…', 'write', { key: '⌘N', alias: 'create blank make note' }),
  item('text', 'Search text…', 'find', { key: '⌥⌘F', alias: 'full text words passage' }),
];
function settingsItems() {
  const q = view.q.trim().replace(/^>\s*/, '').replace(/\?$/, '');
  const desiredSize = sizeRequest(q),
    desiredTheme = themeRequest(q),
    stopped = settings.paused[chapter];
  const why =
    terms(q) === 'explain suggestions' ||
    (stopped ? /^(pause|stop|disable|turn off) /i : /^(enable|resume|turn on) /i).test(q);
  return [
    item('theme', desiredTheme ? 'Try ' + desiredTheme + ' theme' : 'Change theme', 'theme', {
      tip: settings.skin,
      alias: 'appearance themes dark light switch colors colours paper aurora neon midnight',
    }),
    item('size', desiredSize ? 'Preview text at ' + desiredSize + ' pt' : 'Text size', 'type', {
      tip: settings.size + ' pt',
      alias: 'reading text font size type bigger smaller increase decrease larger enlarge make text bigger',
    }),
    item(why ? 'explain' : 'auto', why ? 'Check Autocomplete' : 'Autocomplete', 'suggest', {
      tip: isPrivate() ? 'Off' : stopped ? 'Paused' : 'On',
      alias: 'explain pause hide turn off resume tab smart suggestions writing settings',
    }),
    item('proof', 'Proofread', 'books', {
      tip: 'Temporary',
      alias: 'focus temporary reading setup distraction free proofread mode',
    }),
    ...Object.entries(prefs).map(([id, { name, icon, hint, terms }]) =>
      item('pref:' + id, name, icon, { alias: terms + ' settings', tip: 'Open', open: true, sub: hint })
    ),
  ];
}
function documents(q, scope) {
  const r = q.toLowerCase().trim();
  return Object.keys(notes)
    .filter((id) => scope === 'All libraries' || notes[id].dir.startsWith(scope + ' / '))
    .filter((id) => match(path(id) + ' ' + (notes[id].heading || ''), r))
    .sort((a, b) => score(b) - score(a));
  function score(id) {
    let t = notes[id].title.toLowerCase();
    return r === t || r === t + '.md' ? 3 : t.startsWith(r) ? 2 : t.includes(r) ? 1 : 0;
  }
}
const fileItem = (id) =>
  item('open:' + id, notes[id].title, notes[id].cloud ? 'cloud' : 'paper', {
    file: id,
    sub: notes[id].dir.replace(' / ', '  ›  '),
    do: notes[id].cloud ? 'Download & Open' : 'Open',
  });
function sectionFor(str) {
  const name = str
    .replace(/^(go to |take me to |open )?((settings|preferences) )?/, '')
    .replace(/ (settings|preferences)$/, '');
  return has(prefs, name) ? name : null;
}
function listModel() {
  const q = view.q.trim(),
    k = view.kind,
    matches = (it, str) => match(it.name + ' ' + (it.alias || ''), str);
  const groups = [];
  function add(name, rows) {
    if (rows.length) groups.push([name, rows]);
  }
  if (k === 'quick') {
    const raw = q.replace(/^[>?]/, '').trim(),
      str = terms(raw),
      cmd = q.startsWith('>');
    const ask = q.startsWith('?') || (!cmd && q.endsWith('?') && str === raw.slice(0, -1).toLowerCase());
    const opts = mainActions().filter((it) => it.id !== 'passage' || chapter === 'night');
    const saved = shortcuts.map((s, i) =>
      item('shortcut:' + i, s.name, 'sound', { tip: 'Saved', alias: 'my commands saved voice', sub: s.summary })
    );
    if (q === '') {
      add(
        'Recent notes',
        ['plan', 'lagoon', 'journal']
          .filter((id) => !view.scope || view.scope === 'All libraries' || notes[id].dir.startsWith(view.scope))
          .map(fileItem)
      );
      add('My commands', saved);
      add('Quick actions', opts.slice(0, 4));
    } else {
      const files = cmd ? [] : documents(q, view.scope || 'All libraries');
      add('Notes', files.map(fileItem));
      if (!cmd && q.startsWith('#') && chapter === 'night') {
        const heads = ['Blue hour', 'Before sunrise', 'Camera settings'];
        add(
          'In this note',
          heads.filter((t) => match(t, q.slice(1))).map((t) => item('head:' + t, t, 'heading', { do: 'Jump' }))
        );
      }
      // Match what the person named the command before applying aliases like “Paper” → “theme”.
      if (!q.startsWith('?')) {
        const exact = (it) => it.name.toLowerCase() === raw.toLowerCase();
        add(
          'My commands',
          saved.filter((it) => matches(it, raw)).sort((a, b) => Number(exact(b)) - Number(exact(a)))
        );
      }
      if (ask) {
        add('Ask', [
          item('askQuery', 'Ask my notes…', 'ask', {
            sub: raw || 'Choose a question and sources',
            do: 'Choose sources',
          }),
        ]);
        return groups;
      }
      let hits = opts.filter((it) => matches(it, str));
      const section = sectionFor(str);
      if (str === 'autocomplete' || section) hits = [];
      if (str.includes('dictat') && /^(where|how) /i.test(raw)) hits = [];
      if (str === 'voice') hits = opts.filter((it) => ['voice', 'localVoice'].includes(it.id));
      add('Actions', hits);
      const destination = section || (str.includes('dictat') ? 'writing' : null);
      const settingsRows = settingsItems().filter((it) =>
        destination ? it.id === 'pref:' + destination : matches(it, str)
      );
      add('Settings', settingsRows);
      if (raw && !cmd) {
        const more = [
          item('text', 'Search text for “' + raw + '”', 'find', { do: 'Search' }),
          item('create', 'New note “' + raw + '”', 'write', { do: 'Name note' }),
          item('askQuery', 'Ask my notes…', 'ask', { do: 'Choose sources' }),
        ];
        add(
          'More',
          more.filter((it) => !hits.some((hit) => hit.id === it.id || (hit.id === 'ask' && it.id === 'askQuery')))
        );
      }
    }
  } else if (k === 'target') {
    const id = view.id;
    const acts = [
      item('link', 'Insert a link here', 'link', { sub: 'Keep writing in ' + label(chapter), do: 'Insert link' }),
      item('append', 'Add to this note…', 'pen', { sub: 'Preview before saving' }),
      ...(id === 'plan' || id === 'log'
        ? [item('compare', 'Compare with last read', 'change', { key: '⇧⌘D' })]
        : []),
      item('open:' + id, 'Open note', 'paper'),
      item('finder', 'Show in Finder', 'folder', { key: '⌘↩' }),
    ];
    add(
      'Actions for ' + label(id),
      acts.filter((it) => matches(it, q))
    );
  } else if (k === 'settings') {
    const section = sectionFor(terms(q));
    const rows = settingsItems();
    if (section) return [['Open in Settings', rows.filter((it) => it.id === 'pref:' + section)]];
    add(
      'Change here',
      rows.filter((it) => !it.open && matches(it, terms(q)))
    );
    add(
      'Open in Settings',
      rows.filter((it) => it.open && matches(it, terms(q)))
    );
  } else if (k === 'passage') {
    const acts = [
      item('edit:list', 'Make a checklist', 'list', {
        alias: 'tasks turn into a list to do checkboxes checklist',
        tip: 'On this Mac',
        do: 'Preview',
      }),
      item('edit:short', 'Make it shorter', 'short', {
        alias: 'shorten concise tighten trim',
        tip: 'Codex',
        do: 'Review request',
      }),
      item('research', 'Find a source…', 'globe', { alias: 'web search exa research' }),
    ];
    add(
      'Selection',
      acts.filter((it) => matches(it, q))
    );
    if (q && !groups.length)
      add('Try an edit', [item('edit:short', 'Try a shorter version', 'short', { tip: 'Demo' })]);
  } else if (k === 'headings') {
    const list = chapter === 'night' ? ['Blue hour', 'Before sunrise', 'Camera settings'] : ['Opening paragraph'];
    add(
      label(chapter),
      list.filter((t) => match(t, q)).map((t) => item('head:' + t, t, 'heading', { do: 'Jump' }))
    );
  } else if (k === 'text') {
    const hits = [];
    for (const [id, n] of Object.entries(notes)) {
      if (n.cloud || (view.scope && view.scope !== 'All libraries' && !n.dir.startsWith(view.scope + ' / ')))
        continue;
      const passages = [
        n.intro,
        n.passage,
        n.added,
        n.ref,
        ...quotes.filter((r) => r.id === id).map((r) => r.text),
      ];
      const snippet = passages.find((text) => text && match(text, q));
      if (snippet) hits.push({ ...fileItem(id), sub: snippet });
    }
    add(view.scope || 'In sample notes', hits);
  }
  return groups;
}
function positionPassage() {
  const ref = $('excerpt'),
    layer = $('layer');
  if (!ref || !layer.querySelector('.attached')) return;
  const box = ref.getBoundingClientRect(),
    parent = layer.getBoundingClientRect();
  layer.style.setProperty(
    '--below',
    Math.min(Math.round(box.bottom - parent.top + 9), parent.height - 230) + 'px'
  );
  layer.style.setProperty('--indent', Math.max(10, Math.round(box.left - parent.left)) + 'px');
}
new ResizeObserver(positionPassage).observe($('mac'));
function peekPane(it) {
  if (!it) return '<p class="notice">Select a note to see a preview.</p>';
  if (it.file) {
    const n = notes[it.file];
    if (n.cloud)
      return `<div class="hintIcon">${ic('cloud')}</div><h3>In iCloud</h3><p>This note will download only when you open it.</p>`;
    const photo = ['night', 'plan', 'journal'].includes(it.file);
    const art = photo ? '<div class="art"></div>' : ic('paper', 'soft');
    return (
      art +
      `<h3>${esc(n.heading || n.title)}</h3><p>${esc(n.added || n.intro)}</p>` +
      (it.file === 'plan' ? `<div class="here">${ic('recent')} 1 change since you read this</div>` : '')
    );
  }
  const hints = {
    voice: 'Speak first. You can pick a note and turn your words into a list once you’ve finished.',
    ask: 'Ask “Which frame did we pick?” and check the answer against your own notes.',
    history: 'Compare the shoot plan and exposure log with the versions you read.',
    settings: 'Search all seven sections, or try a different theme without closing your note.',
    suggest: 'Ask for a few more words here. Tab accepts. Escape keeps your sentence as it was.',
    localVoice: 'Transcribe speech on this Mac and insert your words as spoken.',
    text: 'Find a phrase inside a note, even if the filename slips your mind.',
    create: 'Choose a title and make a new Markdown note in Field Notes.',
    size: 'Preview a new reading size against the page. Escape cancels.',
    theme: 'Compare Neon, Midnight, Aurora and Paper on your open note.',
    proof: 'Try a paper background with larger type and tuck away the sidebar until you’re done.',
    explain: 'Check what’s keeping suggestions from appearing in this note.',
    auto: 'Pause suggestions for this note without changing Write by Voice.',
    passage: 'Select a passage to try turning it into a checklist.',
    headings: 'Jump straight to a section in the current note.',
    askQuery: 'Check the excerpts first. Only the next step lets you send the question.',
  };
  return `<div class="hintIcon">${ic(it.icon)}</div><h3>${esc(it.name)}</h3><p>${esc(hints[it.id] || it.sub || 'Review this action before making a change.')}</p>`;
}
function listContent() {
  const groups = listModel();
  picks = groups.flatMap((g) => g[1]);
  const k = view.kind,
    quick = k === 'quick';
  const dup = (it) => it.file && picks.some((other) => other !== it && other.file && other.name === it.name);
  cursor = Math.max(0, Math.min(view.index, picks.length - 1));
  let pos = -1;
  let html = '';
  groups.forEach(([name, items], i) => {
    const scope =
      quick && i === 0 && !view.q.startsWith('>') && (!view.q || items[0].file || view.scope)
        ? button('scope', esc(view.scope || 'All libraries') + ic('down'), 'pill', 'Choose a library')
        : '';
    html += `<div class="group" role="presentation">${esc(name)}${scope}</div>`;
    for (const it of items) {
      pos++;
      const right = it.file ? '' : it.key ? key(it.key) : esc(it.tip || '') + (it.open ? ic('go') : '');
      html += `<div id="pick${pos}" class="row ${dup(it) ? 'homonym' : ''}" role="option" aria-selected="false" data-do="pick:${pos}" title="${esc(it.file ? path(it.file) : it.name)}">
        ${ic(it.icon)}<span class="data"><strong>${esc(it.name)}</strong>${it.sub ? '<small>' + esc(it.sub) + '</small>' : ''}</span>
        <span class="suffix">${right}</span>
        ${it.file ? button('action:' + pos, 'Actions ' + key('→'), 'ak', 'Actions for ' + label(it.file)) : ''}
      </div>`;
    }
  });
  if (!picks.length)
    html = `<div class="empty">${ic('find')}<strong>${k === 'text' ? 'No matching passages' : 'No matching actions'}</strong>${k === 'text' ? 'Try “ridge” or “green”.' : 'Try a shorter search.'}</div>`;
  return html;
}
function highlight(idx) {
  const prev = $('pick' + cursor);
  if (prev) {
    prev.classList.remove('pick');
    prev.setAttribute('aria-selected', 'false');
  }
  cursor = view.index = idx;
  const el = $('pick' + idx);
  $('query')?.removeAttribute('aria-activedescendant');
  if (el) {
    el.classList.add('pick');
    el.setAttribute('aria-selected', 'true');
    $('query').setAttribute('aria-activedescendant', el.id);
    const list = $('choices');
    if (idx === 0) list.scrollTop = 0;
    else if (el.offsetTop + el.offsetHeight > list.scrollTop + list.clientHeight)
      list.scrollTop = el.offsetTop + el.offsetHeight - list.clientHeight + 3;
    else if (el.offsetTop < list.scrollTop) list.scrollTop = el.offsetTop - 3;
  }
  const it = picks[idx];
  const k = view.kind;
  const info = it?.file
    ? path(it.file)
    : k === 'passage'
      ? 'Selected text'
      : k === 'target'
        ? path(view.id)
        : k === 'settings'
          ? 'Settings'
          : k === 'quick'
            ? 'Type > for actions'
            : 'Esc to go back';
  const exit =
    k === 'passage'
      ? button('quick', ic('find') + ' Quick Open', 'last')
      : `<span class="path" title="${esc(info)}">${esc(info)}</span>`;
  $('listfoot').innerHTML =
    exit +
    spacer +
    (it ? button('activate', esc(it.do || (it.open ? 'Open Settings' : 'Choose')) + key('↩'), 'last') : '');
  if ($('peek')) $('peek').innerHTML = peekPane(it);
  if (k === 'quick' && layout === 'line') {
    $('listfoot').innerHTML =
      button('expand', ic('down') + esc(picks.length + ' matches'), 'small', 'Show all results') +
      spacer +
      (it?.file ? button('action:' + idx, 'Actions ' + key('→'), 'last') : '') +
      (it ? button('activate', esc(it.do || 'Choose') + key('↩'), 'last') : '');
  }
  $('erase').innerHTML = view.q ? iconBtn('clear', 'close', 'Clear search') : '';
}
function listPage() {
  const k = view.kind,
    quick = k === 'quick',
    pass = k === 'passage';
  const configs = {
    quick: 'Find a note or action',
    target: 'Find an action',
    passage: 'Edit selected text',
    headings: 'Find a heading',
    settings: 'Search settings',
    text: 'Search note text',
  };
  const tail =
    pass || quick ? iconBtn(pass ? 'speak' : 'voice', 'mic', pass ? 'Speak an edit' : 'Voice capture', 'mic') : '';
  const results = `<div id="choices" class="scroll list" role="listbox" aria-label="Results">${listContent()}</div>`;
  const left =
    quick && layout === 'peek' ? `<div class="two">${results}<div id="peek" class="scroll"></div></div>` : results;
  return sheet(
    field(configs[k], pass ? 'pen' : 'find', tail, !quick && !pass) +
      left +
      '<div id="listfoot" class="base"></div>',
    pass ? 'attached' : k === 'settings' ? 'settingsList' : quick ? 'launcher layout-' + layout : 'compact'
  );
}

// Direct and reversible edits
function editPage() {
  const list = view.mode === 'list';
  const previewed = list || view.preview;
  const revision = list
    ? '☐  Charge the batteries\n☐  Pack the 20 mm lens\n☐  Check the tide at eight'
    : 'Charge the batteries, pack the 20 mm lens and check the tide at eight.';
  const prompt = view.spoken ? '“Make this shorter. Keep the time.”' : 'Make it shorter';
  const body = previewed
    ? `<div class="proposed">${esc(revision)}</div>`
    : `<div class="prompt">${view.spoken ? ic('sound', 'accent') : ic('short')}${prompt}</div>
    <p class="notice">Codex would receive the selected words and this request. Counts toward your plan.</p>`;
  view.replacement = revision;
  return sheet(
    cap(previewed ? 'Suggested edit' : 'Shorten selection', list ? 'list' : 'pen') +
      `<div class="scroll stack pad">${body}</div>` +
      base(
        `<span class="small">${list ? 'On this Mac' : view.preview ? 'Codex · Sample reply' : 'Selection only'}</span>${spacer}` +
          button('back', 'Back') +
          button(
            previewed ? 'replace' : 'shortPreview',
            previewed ? 'Replace selection' : 'Preview with Codex',
            'primary'
          )
      ),
    'attached'
  );
}
function researchPage() {
  return sheet(
    cap('Research selection', 'globe') +
      `<div class="scroll pad stack"><div class="querybox"><input aria-label="Research question" id="research" value="${esc(view.q)}"></div>
    <div class="notice">Exa would receive just this query. A search uses credits.</div>
    ${view.sample ? '<p class="proposed">In the app, the results would open in Research. This demo uses no credits.</p>' : ''}</div>` +
      base(
        spacer +
          button('back', 'Cancel') +
          button(view.sample ? 'dismiss' : 'exampleSearch', view.sample ? 'Done' : 'Simulate search', 'primary')
      ),
    'attached'
  );
}
const isPrivate = () => notes[chapter].dir.startsWith('Journal / ');
function ghost() {
  if (isPrivate()) return cross('settings', make('explain'));
  if (settings.paused[chapter]) {
    cross('settings', make('auto'));
    return;
  }
  push('confirmLine');
}
function confirmLine() {
  return sheet(
    cap('Suggest the next line', 'suggest') +
      `<div class="pad stack"><p>Ask Codex to continue the paragraph in <b>${esc(label(chapter))}</b>?</p>
    <p class="notice">Uses nearby text, up to 1,000 characters before the cursor and 500 after it. Counts toward your plan.</p></div>` +
      base(button('back', 'Cancel') + spacer + button('ghost', 'Suggest with Codex', 'primary')),
    'quiet'
  );
}
function saveNote(id, key, value, message, extra = {}) {
  const old = notes[id][key],
    oldChapter = chapter;
  notes[id][key] = value;
  finish(
    message,
    () => {
      notes[id][key] = old;
      chapter = oldChapter;
    },
    extra
  );
}
function saveAddition(id, value, msg) {
  const text = notes[id].added;
  saveNote(id, 'added', (text ? text + '\n' : '') + value, msg, { addedTo: id });
}
function addPage() {
  const create = view.kind === 'create';
  const title = create ? 'New note' : 'Add to ' + label(view.id);
  return sheet(
    cap(title, create ? 'write' : 'pen') +
      `<div class="pad stack">
      <label class="notice" for="draft">${create ? 'Field Notes › Iceland · Title' : esc(path(view.id)) + ' · End of note'}</label>
      ${
        create
          ? `<div class="querybox"><input id="draft" placeholder="Note title" maxlength="65" value="${esc(view.q)}"></div>`
          : `<textarea class="querybox" id="draft" rows="3" placeholder="Add a thought…">${esc(view.q)}</textarea>`
      }
      <span class="notice" id="validation"></span></div>` +
      base(
        button('back', 'Cancel') +
          spacer +
          button('confirmAdd', create ? 'Create note' : 'Append to note', 'primary')
      ),
    'quiet'
  );
}
function saveDraft() {
  const val = $('draft').value.trim();
  if (!val) {
    $('validation').textContent = 'Enter ' + (view.kind === 'create' ? 'a title.' : 'some text.');
    return;
  }
  if (view.kind === 'append') return saveAddition(view.id, val, 'Added to ' + label(view.id));
  const title = val.replace(/\.md$/i, '');
  if (!title || /[/:]/.test(title)) {
    $('validation').textContent = 'Choose a file name without slashes or colons.';
    return;
  }
  if (
    Object.values(notes).some(
      (n) => n.title.toLowerCase() === title.toLowerCase() && n.dir === 'Field Notes / Iceland'
    )
  ) {
    $('validation').textContent = 'A note here already has that name.';
    return;
  }
  const id = 'new' + Object.keys(notes).length,
    old = chapter;
  notes[id] = { title, dir: 'Field Notes / Iceland', intro: 'Your new note is ready.' };
  chapter = id;
  finish('Created ' + label(id), () => {
    chapter = old;
    delete notes[id];
  });
}
function simpleList(title, icon, content) {
  return sheet(cap(title, icon) + `<div class="scroll list">${content}</div>`, 'quiet');
}
function simpleRow(id, icon, name, tip = '', active = false) {
  return button(
    id,
    ic(icon) +
      `<span class="data"><strong>${esc(name)}</strong>${tip ? '<small>' + esc(tip) + '</small>' : ''}</span>` +
      (active ? ic('check', 'accent') : ''),
    'row' + (active ? ' pick' : '')
  );
}
function simplePages() {
  if (view.kind === 'scope')
    return simpleList(
      'Search in',
      'books',
      ['All libraries', 'Field Notes', 'Journal', 'Studio', 'Archive']
        .map((n, i) =>
          simpleRow('library:' + n, i ? 'folder' : 'books', n, '', n === (view.library || 'All libraries'))
        )
        .join('')
    );
  if (view.kind === 'cloud')
    return simpleList(
      label(view.id),
      'cloud',
      simpleRow('open:' + view.id, 'cloud', 'Download & Open', 'Only this sample file') +
        simpleRow('finder', 'folder', 'Show in Finder')
    );
  if (view.kind === 'finder')
    return sheet(
      cap('Show in Finder', 'folder') +
        `<div class="pad stack"><p>${esc(path(view.id))}</p><p class="notice">The Mac app would reveal this file in Finder.</p></div>` +
        base(spacer + button('back', 'Done', 'primary')),
      'quiet'
    );
}

// A capture starts as text on this Mac. An optional formatting step comes later.
const formats = {
  raw: ['As spoken', ''],
  list: ['Checklist', '☐  Set the alarm for 4:30\n☐  Pack the spare battery\n☐  Text Liv at the lagoon'],
  journal: [
    'Field log',
    'Tomorrow at the lagoon\n\nSet the alarm for 4:30. Pack the spare battery before leaving, then text Liv when we reach the lagoon.',
  ],
};
function waveform() {
  const ticks = Array.from({ length: 98 }, (_, i) => {
    const phase = i / 97,
      shape = Math.sin(phase * Math.PI);
    const rise = Math.abs(Math.sin(i * 0.151) * Math.cos(0.063 * i + 2.3));
    const h = (
      3 +
      (Math.sin(i * 3.13 + 0.4) + Math.cos(i * 2.1) + 2.7) * 3 * shape +
      (32 + 13 * Math.sin(i * 4.9)) * rise * shape
    ).toFixed(2);
    return `<i style="--h:${h}px;--p:${i}%;--delay:${((-1.3 * i) % 2).toFixed(2)}s"></i>`;
  });
  return `<div class="soundscape ${view.play ? 'playing' : ''}" aria-hidden="true">${ticks.join('')}</div>`;
}
function voicePage() {
  const v = view,
    speak = v.kind === 'spoken',
    raw = v.format === 'raw',
    dest = v.dest || 'plan';
  const quote = speak ? 'Make this shorter. Keep the time.' : v.text;
  const destination = dest === 'new' ? 'New note in Iceland' : notes[dest].title;
  const target = button(
    'destination',
    ic('folder') + esc(destination) + ic('down', 'mini'),
    'destination',
    'Choose destination. ' + destination
  );
  const toggle = iconBtn(
    'replay',
    v.play ? 'square' : 'play',
    v.play ? 'Finish sample' : 'Replay example',
    'echo'
  );
  const tip = speak
    ? 'A sample voice instruction'
    : raw
      ? 'Local transcription. No audio leaves this Mac.'
      : 'Only the transcript goes to Codex. Uses your plan.';
  const speech = `<div class="speech">
    <div class="line">${toggle}${waveform()}<span id="elapsed" class="small">${v.play ? '0:00' : speak ? '0:03' : '0:09'}</span></div>
    <p id="spoken" data-words="${esc(quote)}">${esc(quote)}</p></div>`;
  const formatBtns = Object.entries(formats)
    .filter(([id]) => !v.local || id === 'raw')
    .map(([key, [name]]) => button('format:' + key, name, '', '', 'aria-pressed="' + (key === v.format) + '"'))
    .join('');
  return sheet(
    cap(
      speak ? 'Speak an edit' : 'Voice capture',
      'sound',
      '<span class="small">Sample</span>',
      stack.length ? 'back' : ''
    ) +
      `<div class="scroll">${speech}${
        speak
          ? ''
          : `<div class="voiceOptions">
      <div class="line"><span class="soft">Save to</span>${target}</div>
      <div class="line"><span class="soft">Format</span>${v.local ? 'As spoken' : `<div class="switch">${formatBtns}</div>`}</div></div>`
      }</div>` +
      base(
        `<span class="small">${tip}</span>${spacer}` +
          button(
            speak ? 'speakDone' : 'voicePreview',
            speak ? 'Review request' : raw ? 'Preview' : 'Preview with Codex',
            'primary'
          )
      ),
    speak ? 'attached' : 'voiceCard'
  );
}
function replay() {
  let wordCount = 0;
  const node = $('spoken'),
    words = node.dataset.words.split(' ');
  const show = () => {
    wordCount++;
    node.innerHTML = `<span>${esc(words.slice(0, wordCount).join(' '))}</span><span class="unsaid"> ${esc(words.slice(wordCount).join(' '))}</span>`;
    $('elapsed').textContent = '0:0' + Math.floor((wordCount / words.length) * (view.kind === 'spoken' ? 3 : 9));
    if (wordCount === words.length) {
      clearInterval(playing);
      view.play = false;
      render();
    }
  };
  show();
  playing = setInterval(show, 390);
}
function destinationPage() {
  return simpleList(
    'Where should this go?',
    'folder',
    [
      ...Array.from(new Set([chapter, view.dest, 'night', 'plan', 'stack', 'log']))
        .filter((id) => id !== 'new')
        .map((id) => simpleRow('place:' + id, 'paper', notes[id].title, notes[id].dir, view.dest === id)),
      simpleRow('place:new', 'write', 'New note', 'Field Notes / Iceland', view.dest === 'new'),
    ].join('')
  );
}
function voicePreview() {
  const v = view,
    newNote = v.dest === 'new';
  const title = newNote ? 'Morning at the lagoon' : notes[v.dest].title;
  const pathLabel = newNote ? 'Field Notes › Iceland › ' + title + '.md' : path(v.dest);
  const out = v.format === 'raw' ? v.text : formats[v.format][1];
  const source =
    v.format === 'list' ? out.replace(/^☐  /gm, '- [ ] ') : v.format === 'journal' ? '## ' + out : out;
  const toggle =
    v.format === 'raw'
      ? ''
      : button('flipSource', v.source ? 'Preview' : 'Markdown', 'inline', '', 'aria-pressed="' + !!v.source + '"');
  return sheet(
    cap(newNote ? 'Create a note' : 'Append to ' + title, 'paper', toggle) +
      `<div class="pad stack scroll"><div class="notice">${esc(pathLabel)}${newNote ? '' : ' · End of note'}</div>
    <p class="proposed ${v.source ? 'rawSource' : ''}">${esc(v.source ? source : out)}</p>
    <div class="line noteLine"><span class="notice">${v.format === 'raw' ? 'As spoken · On this Mac' : 'Codex · Sample formatting'}</span>
    ${spacer}${button('saveAs', ic('bookmark') + 'Save as command', 'inline')}</div></div>` +
      base(
        button('back', 'Change format') +
          spacer +
          button('storeVoice', newNote ? 'Create note' : 'Append to note', 'primary')
      ),
    'voiceCard'
  );
}
function saveCommandPage() {
  const route = view.dest === 'new' ? 'New note in Field Notes / Iceland' : notes[view.dest].title;
  const summary = formats[view.format][0] + ' → ' + route;
  return sheet(
    cap('Save as command', 'bookmark') +
      `<div class="pad stack scroll">
      <label for="name">Next time, type this in Quick Open</label>
      <div class="querybox">${ic('sound', 'accent')}<input id="name" maxlength="36" value="${esc(view.q)}"></div>
      <p>${esc(summary)}</p>
      <p class="notice">This remembers the format and destination in the demo. It leaves out the recording and transcript. You’ll still preview each note.</p>
      <span id="validation" role="status" class="notice"></span>
    </div>` +
      base(button('back', 'Cancel') + spacer + button('remember', 'Save and try it', 'primary')),
    'quiet'
  );
}
function remember() {
  const v = view,
    name = $('name').value.trim();
  if (!name || /^[>?#]/.test(name)) {
    $('validation').textContent = 'Start with a word, like “Pack for tomorrow”.';
    return;
  }
  if (shortcuts.some((s) => s.name.toLowerCase() === name.toLowerCase())) {
    $('validation').textContent = 'A command already has that name.';
    return;
  }
  shortcuts.push({
    name,
    format: v.format,
    dest: v.dest,
    local: v.local,
    summary: formats[v.format][0] + ' → ' + (notes[v.dest]?.title || 'New note'),
  });
  // Keep the new command selected even when a note has the same name.
  openQuick('>' + name);
}
function applyVoice() {
  const v = view;
  const body = v.format === 'raw' ? v.text : formats[v.format][1];
  if (v.dest !== 'new') return saveAddition(v.dest, body, 'Added to ' + notes[v.dest].title);
  let num = 1,
    title = 'Morning at the lagoon';
  while (Object.values(notes).some((n) => n.title === title)) title = 'Morning at the lagoon ' + ++num;
  const id = 'new' + Object.keys(notes).length;
  notes[id] = { title, dir: 'Field Notes / Iceland', intro: body };
  finish(
    'Created ' + title,
    () => {
      delete notes[id];
    },
    { addedTo: id }
  );
}

// Two explicit excerpts ground a small, scripted conversation.
const quotes = [
  {
    id: 'plan',
    section: 'Compare the frames',
    text: 'We chose frame 17. Both ridges are sharp, and the two green folds are still separate.',
  },
  {
    id: 'log',
    section: 'Test frames',
    text: 'Frame 17 — 20 mm, f/1.8, 3 s, ISO 1600. Frame 18 — 35 mm, f/2, 5 s, ISO 2000. The sky blurred on the longer exposure.',
  },
];
function sourcesBar() {
  const count = excerpts.filter(Boolean).length;
  return button(
    'sources',
    ic('books') + count + ' excerpt' + (count === 1 ? '' : 's') + ic('down', 'mini'),
    'libraryPick',
    'Choose excerpts to share with Codex'
  );
}
function sourcesPage() {
  return sheet(
    cap('Choose excerpts', 'books') +
      `<div class="scroll pad stack"><p class="notice">Field Notes only. Review exactly what Codex would see. Uncheck a passage to leave it out of this question.</p>${quotes
        .map(
          (q, i) => `<label class="excerpt">
    <input type="checkbox" data-source="${i}" ${excerpts[i] ? 'checked' : ''}><span><strong>${notes[q.id].title}</strong><small>${q.section}</small><span>${esc(q.text)}</span></span></label>`
        )
        .join('')}
    <div class="line small">${ic('lock')} Journal is private and stays out of this search.</div></div>` +
      base('<span class="path">No files or folders shared</span>' + button('back', 'Done', 'primary'))
  );
}
function response(q) {
  const first = excerpts[0],
    second = excerpts[1];
  if (/(cost|price|buy|sold|paid|\$|dollars|budget)/i.test(q))
    return { message: 'I couldn’t find a price in the selected excerpts.', refs: [] };
  if (
    !/frame|exposure|setting|lens|camera|pick|shutter|why|17|18|lagoon|aurora|choose|iso|sharp|aperture|winner|compar|photo|shot/i.test(
      q
    )
  )
    return {
      message:
        'This demo has replies about the winning frame, exposure and lens price. Try one of the sample questions.',
      refs: [],
    };
  if (/18|instead|blur|compar|why/i.test(q)) {
    return second
      ? {
          message:
            'Frame 18 used a five-second exposure at 35 mm. The sky blurred. Frame 17 used just three seconds.' +
            (first ? ' The ridges stayed sharp and the two folds of light stayed distinct.' : ''),
          refs: first ? [1, 0] : [1],
        }
      : {
          message:
            'The shoot plan says both ridges looked sharp in frame 17. It doesn’t say what happened in frame 18.',
          refs: [0],
        };
  }
  if (first && second)
    return {
      message:
        'We picked frame 17. Both ridges were sharp, with two distinct folds of light. The camera was set to 20 mm at f/1.8, 3 seconds and ISO 1600.',
      refs: [0, 1],
    };
  if (first)
    return {
      message:
        'We chose frame 17 because both ridges were sharp. The selected passage doesn’t give the camera settings.',
      refs: [0],
    };
  return {
    message:
      'The log gives 20 mm, f/1.8, 3 seconds and ISO 1600 for frame 17. It doesn’t say which frame we chose.',
    refs: [1],
  };
}
function chatBlock(exchange) {
  const { q, message, refs } = exchange;
  return `<article class="exchange"><div class="question">${esc(q)}</div>
    <p class="answer">${esc(message)}</p>
    ${refs.length ? `<div class="quotes">${refs.map((i) => button('cite:' + i, ic('paper') + esc(notes[quotes[i].id].title) + ic('go', 'mini'), 'sourceTag')).join('')}</div>` : ''}
    </article>`;
}
function askPage() {
  const v = view,
    docked = v.kind === 'pinned',
    list = chat.map(chatBlock).join('');
  const any = excerpts.some(Boolean);
  const ready = any && v.q.trim();
  const extra = chat.length
    ? iconBtn(docked ? 'float' : 'pin', 'pane', docked ? 'Return to palette' : 'Keep chat in inspector')
    : '';
  const top = cap('Ask my notes', 'ask', extra, stack.length ? 'back' : '');
  const composer = `<div class="composer">
    <div class="askText"><textarea id="prompt" rows="${docked ? 3 : 2}" aria-label="Ask about your notes" placeholder="${chat.length ? 'Ask a follow-up…' : 'What would you like to know?'}" maxlength="480">${esc(v.q)}</textarea>
    <div class="line">${sourcesBar()}${spacer}${button('send', 'Ask Codex ' + ic('arrow'), 'primary', '', ready ? '' : 'disabled')}</div></div>
    <div class="notice">${any ? 'Codex would see this question and the excerpts you chose. Earlier messages stay here. Uses your plan.' : 'Choose a passage to ask a question.'}</div></div>`;
  const last = chat.at(-1);
  const hasRefs = last?.refs.length;
  const example = last?.q === question ? follow : question;
  const history = list
    ? `<div class="conversation scroll"><div class="chatLog">${list}</div>
      <div class="chatControls">${hasRefs ? button('insertAnswer', ic('link') + 'Insert with links', 'insert') : ''}
      ${button('prefill', esc(example), 'askAgain', 'Ask a sample follow-up', 'data-text="' + esc(example) + '"')}</div></div>`
    : `<div class="askIntro scroll"><div class="group">From Field Notes</div>
      ${quotes.map((r, i) => button('sources', ic('paper') + `<span class="data"><strong>${notes[r.id].title}</strong><small>${r.section}</small></span>` + ic(excerpts[i] ? 'check' : 'add', excerpts[i] ? 'accent' : 'soft'), 'row')).join('')}
      <div class="notice">${ic('lock')} Journal stays private. ${button('sources', 'Review excerpts', 'inline')}</div></div>`;
  return sheet(top + history + composer, docked ? 'docked' : 'conversationSheet');
}
function send() {
  if (!view.q.trim() || !excerpts.some(Boolean)) return;
  chat.push({ q: view.q.trim(), ...response(view.q.trim()) });
  view.q = '';
  render();
}
function citePage() {
  const ref = quotes[view.idx];
  return sheet(
    cap(notes[ref.id].title, 'paper') +
      `<div class="scroll pad stack"><div class="notice">${esc(path(ref.id))}</div>
    <strong>${ref.section}</strong><blockquote class="proposed">${esc(ref.text)}</blockquote></div>` +
      base(button('back', 'Back to chat') + spacer + button('readSource', 'Show in note', 'primary')),
    'quiet'
  );
}
function insertAnswer() {
  const a = chat.at(-1);
  if (!a?.refs.length) return;
  const refs = a.refs.map((i) => '[[' + notes[quotes[i].id].title + '#' + quotes[i].section + ']]').join(' ');
  saveAddition(chapter, a.message + '\n' + refs, 'Inserted answer and source links');
}

// Settings routes. Only low-risk choices have an inline editor.
const prefs = {
  writing: {
    name: 'Writing',
    icon: 'pen',
    terms:
      'writing suggestions autocomplete AI dictate dictation smart voice microphone shortcut prompt speak model',
    hint: 'Autocomplete, Write by Voice, dictation',
    rows: [
      ['Autocomplete', 'On'],
      ['Write by Voice', 'Codex'],
      ['Dictation', 'Apple Speech · On this Mac'],
    ],
  },
  agents: {
    name: 'Agents',
    icon: 'agent',
    terms: 'sharing permissions folders access connect agent server local setup mcp codex',
    hint: 'Connected apps and library access',
    rows: [
      ['Agent access', 'On'],
      ['Field Notes', 'Read & Write'],
      ['Journal', 'Off'],
    ],
  },
  reading: {
    name: 'Reading',
    icon: 'type',
    terms: 'text bigger reading font typeface lines column width size',
    hint: 'Text, spacing and width',
    rows: [
      ['Text size', '16 pt'],
      ['Line spacing', '1.5×'],
      ['Column width', 'Comfortable'],
    ],
  },
  appearance: {
    name: 'Appearance',
    icon: 'theme',
    terms: 'themes appearance icon dark light system palette color aurora motion',
    hint: 'Themes and motion',
    rows: [
      ['Theme', 'Neon'],
      ['Empty reader', 'Animated'],
      ['App icon', 'Neon'],
    ],
  },
  privacy: {
    name: 'Privacy',
    icon: 'lock',
    terms: 'scripts javascript crash privacy diagnostics',
    hint: 'HTML previews and diagnostics',
    rows: [
      ['Share diagnostics', 'Off'],
      ['Run JavaScript in HTML files', 'Off'],
    ],
  },
  research: {
    name: 'Research',
    icon: 'globe',
    terms: 'credits research web budget spending exa',
    hint: 'Search service and spending',
    rows: [
      ['Search provider', 'Exa'],
      ['Spending limit', 'Monthly'],
    ],
  },
  usage: {
    name: 'Usage',
    icon: 'usage',
    terms: 'cost today usage history spend statistics time tokens',
    hint: 'Your writing and reading activity',
    rows: [
      ['This week', '7 days'],
      ['Notes opened', '27'],
      ['Time dictating', '12 minutes'],
    ],
  },
};
function prefsPage() {
  const id = view.id,
    p = prefs[id];
  const sections = Object.entries(prefs)
    .map(([k, val]) => button('goto:' + k, ic(val.icon) + val.name, 'sideLink ' + (k === id ? 'pick' : '')))
    .join('');
  const values = {
    'Text size': settings.size + ' pt',
    Theme: settings.skin,
    Autocomplete: isPrivate() ? 'Off for Journal' : settings.paused[chapter] ? 'Paused here' : 'On',
  };
  const editors = { 'Text size': 'size', Theme: 'theme', Autocomplete: 'auto' };
  const wall = p.rows
    .map(([name, val]) => {
      const action = editors[name];
      const value = action ? button(action, values[name] + ic('r', 'mini'), 'inline settingsEdit') : val;
      return `<div class="line"><span>${name}</span><span>${value}</span></div>`;
    })
    .join('');
  const tip =
    id === 'agents'
      ? 'Review folder access here. Opening this page changes nothing.'
      : id === 'writing'
        ? 'Set up Autocomplete and Write by Voice separately.'
        : 'The palette brings you straight to this section.';
  return sheet(
    cap('Settings', 'tune', '<span class="small">Sample settings</span>') +
      `<div class="prefGrid scroll"><div class="prefLinks">${sections}</div><div class="prefContent"><h2>${p.name}</h2><div>${wall}</div><p class="notice">${tip}</p></div></div>` +
      base(button('back', 'Back to results') + spacer + button('dismiss', 'Done', 'primary')),
    'wide'
  );
}
function proofPage() {
  if (view.kind === 'proofReading')
    return sheet(
      `<div class="line">${ic('books')} Proofreading</div>${button('endProof', 'Done ' + key('Esc'), 'btn')}`,
      'proofStrip'
    );
  return sheet(
    cap('Proofread', 'books') +
      `<div class="stack pad"><p>Paper · 19 pt · Sidebar hidden</p>
    <p class="notice">Try this page with fewer distractions. Done or Escape brings back ${settings.skin} and ${settings.size} pt text.</p></div>` +
      base(button('back', 'Cancel') + spacer + button('beginProof', 'Start reading', 'primary')),
    'adjust'
  );
}
function explainPage() {
  const paused = settings.paused[chapter];
  const reason = isPrivate()
    ? 'Writing tools are off for Journal. This note stays private.'
    : paused
      ? 'You paused suggestions in this note. Your other notes still use their own settings.'
      : 'Suggestions are on. Type a few words, then pause. Only Live and Source show suggestions.';
  return sheet(
    cap('Autocomplete', 'suggest') +
      `<div class="stack pad"><strong>${esc(label(chapter))}</strong><p>${reason}</p><p class="notice">Review excluded libraries in Writing settings.</p></div>` +
      base(button('back', 'Back') + spacer + button('pref:writing', 'Writing settings ' + ic('go'), 'primary')),
    'quiet'
  );
}
function adjustPage() {
  const k = view.kind;
  let contents,
    ok = 'Apply',
    title,
    icon,
    description;
  if (k === 'theme') {
    title = 'Change theme';
    icon = 'theme';
    contents = `<div class="themegrid">${Object.entries(skins)
      .map(([s, c]) =>
        button(
          'chose:' + s,
          `<span class="paint" style="--c:${s === 'Paper' ? '#1762bf' : c}" data-paint="${s}"><i>Aa</i><i></i><i></i></span>${s}`,
          'paintChoice',
          '',
          'aria-pressed="' + (skin() === s) + '"'
        )
      )
      .join('')}</div>`;
    description = '← → to preview. Esc restores ' + settings.skin + '.';
  } else if (k === 'size') {
    title = 'Text size';
    icon = 'type';
    contents = `<div class="sizeControl"><span>A</span><input id="textSize" aria-label="Text size" min="13" max="24" type="range" step="1" value="${preview?.size || settings.size}"><b>A</b><output id="pt">${preview?.size || settings.size} pt</output></div>`;
    description = 'Preview on the open note. Esc to cancel.';
  } else {
    const enabled = !settings.paused[chapter];
    title = 'Autocomplete';
    icon = 'suggest';
    contents = `<div class="pad stack">
    <p>${enabled ? 'Pause suggestions in ' : 'Resume suggestions in '}<b>${esc(label(chapter))}</b>?</p>
    <p class="notice">${enabled ? 'Write by Voice stays available. Your other notes keep their settings.' : 'Suggestions can send nearby text to Codex while you type. Uses your plan.'}</p></div>`;
    ok = enabled ? 'Pause here' : 'Resume here';
    description = '';
  }
  return sheet(
    cap(title, icon, k === 'auto' ? button('pref:writing', 'Writing settings ' + ic('go'), 'small') : '') +
      contents +
      base(
        (description ? `<span class="small">${description}</span>` : button('back', 'Cancel')) +
          spacer +
          button('applyPref', ok, 'primary')
      ),
    'adjust ' + (k === 'auto' ? '' : 'popdown')
  );
}
function applyPref() {
  const old = { ...settings },
    k = view.kind;
  if (k === 'auto') settings.paused = { ...settings.paused, [chapter]: !settings.paused[chapter] };
  else Object.assign(settings, preview);
  const feedback =
    k === 'theme'
      ? settings.skin + ' theme applied'
      : k === 'size'
        ? 'Text size set to ' + settings.size + ' pt'
        : settings.paused[chapter]
          ? 'Suggestions paused for this note'
          : 'Suggestions resumed';
  finish(feedback, () => {
    settings = old;
  });
}

// An optional, wider layout when comparing two versions is the task.
const diffs = [
  {
    id: 'plan',
    author: 'Codex',
    when: '9:41 AM',
    heading: 'Compare the frames',
    before: 'We still need to pick a frame for the print.',
    after: quotes[0].text,
    delta: '+2  −1',
  },
  {
    id: 'log',
    author: 'Claude Code',
    when: '9:18 AM',
    heading: 'Test frames',
    before: 'The longer exposure might work for the second shot.',
    after: quotes[1].text,
    delta: '+3  −1',
  },
];
function changesPage() {
  const d = diffs[view.idx],
    newer = view.stale;
  return sheet(
    cap('Catch up', 'recent', '<span class="small">Since your last read</span>', stack.length ? 'back' : '') +
      `<div class="compare scroll">
      <div class="versions"><div class="group">Field Notes</div>${diffs
        .map((item, i) =>
          button(
            'revision:' + i,
            `<span class="data"><strong>${notes[item.id].title}</strong><small>${item.author} · ${item.when}</small></span>`,
            'row' + (view.idx === i ? ' pick' : ''),
            '',
            'aria-pressed="' + (i === view.idx) + '"'
          )
        )
        .join('')}</div>
      <div class="patch"><div class="line small">${ic('paper')} ${esc(label(d.id))}${spacer}${newer ? 'Updated again' : d.delta}</div>
      <h3>${d.heading}</h3>
      <div class="before"><span>−</span>${esc(d.before)}</div>
      <div class="after"><span>+</span>${esc(d.after)}</div>
      ${newer ? '<div class="warn">A newer edit is waiting. Refresh to see it before you jump.</div>' : view.refreshed ? '<div class="after"><span>+</span>Print a small proof before Friday.</div>' : ''}</div>
    </div>` +
      base(
        `<span class="keyline">${ic('inbox')} Still in Inbox</span>` +
          spacer +
          button(newer ? 'refresh' : 'openChange', newer ? 'Refresh' : 'Open passage ' + key('↩'), 'primary')
      ),
    'wide'
  );
}
function render() {
  clearInterval(playing);
  picks = [];
  showTab();
  tint();
  behind();
  const k = view.kind;
  let content = '';
  const pages = {
    edit: editPage,
    helpResearch: researchPage,
    confirmLine,
    proof: proofPage,
    proofReading: proofPage,
    explain: explainPage,
    create: addPage,
    append: addPage,
    scope: simplePages,
    finder: simplePages,
    cloud: simplePages,
    voice: voicePage,
    saveCommand: saveCommandPage,
    spoken: voicePage,
    destination: destinationPage,
    voicePreview,
    ask: askPage,
    pinned: askPage,
    sources: sourcesPage,
    citation: citePage,
    preference: prefsPage,
    theme: adjustPage,
    size: adjustPage,
    auto: adjustPage,
    changes: changesPage,
  };
  if (k !== 'reader') content = has(pages, k) ? pages[k]() : listPage();
  $('layer').innerHTML = content;
  if (k === 'reader' && view.ghost) {
    $('status').innerHTML =
      `<span>Suggestion</span>${button('accept', 'Accept ' + key('Tab'), 'btn')}${button('dismiss', 'Dismiss ' + key('Esc'))}`;
  } else if (k === 'reader' && notice) {
    $('status').innerHTML =
      ic('check') +
      `<span>${esc(notice)}</span>` +
      (view.evidence ? button('returnChat', 'Back to chat') : '') +
      (view.addedTo && view.addedTo !== chapter ? button('openAdded', 'View') : '') +
      (undo ? button('undo', 'Undo') : '') +
      iconBtn('dismiss', 'close', 'Dismiss');
  } else $('status').innerHTML = '';
  if ($('choices')) highlight(cursor);
  positionPassage();
  if (k === 'reader' && (view.ghost || view.doneLine || view.addedTo === chapter)) {
    const pane = $('reader').querySelector('.readerpage');
    pane.classList.add('revealEnd');
    pane.scrollTop = pane.scrollHeight;
  }
  const focus = $('name') || $('query') || $('draft') || $('prompt') || $('research') || $('textSize');
  if (focus) {
    focus.focus({ preventScroll: true });
    if (typeof focus.selectionStart === 'number') focus.setSelectionRange(focus.value.length, focus.value.length);
  } else if (k !== 'reader') {
    const layer = $('layer');
    const first =
      layer.querySelector('.paintChoice[aria-pressed=true], .excerpt input, button.sideLink.pick') ||
      layer.querySelector('.primary,.proofStrip .btn') ||
      layer.querySelector('.row.pick') ||
      layer.querySelector('.row');
    first?.focus({ preventScroll: true });
  } else $('reader').querySelector('[data-do="quick"]')?.focus({ preventScroll: true });
  if ($('spoken') && view.play) replay();
  const log = $('layer').querySelector('.conversation');
  if (log) log.scrollTop = log.scrollHeight;
}
function trial(id) {
  const dest = scene;
  if (id === 'dupes') return start('quick', make('quick', { q: 'Aurora' }));
  if (id === 'target') {
    start('quick');
    return push('target', { id: 'plan' });
  }
  if (id === 'commands') return start('quick', make('quick', { q: '>' }));
  if (id === 'suggest') {
    start(dest);
    return ghost();
  }
  if (id === 'checklist' || id === 'shorten') {
    start('passage');
    return push('edit', { mode: id === 'shorten' ? 'short' : 'list' });
  }
  if (id === 'sayEdit') {
    start('passage');
    return push('spoken', { play: true });
  }
  if (id === 'recipe') {
    start('voice', make('voice', { format: 'list', dest: 'stack', text: transcript }));
    return doIt('saveAs');
  }
  if (id === 'replay' || id === 'pack' || id === 'local' || id === 'choosePlace') {
    start(
      'voice',
      make('voice', {
        dest: id === 'pack' ? 'stack' : 'plan',
        text: transcript,
        play: id === 'replay',
        format: id === 'pack' ? 'list' : 'raw',
      })
    );
    if (id === 'choosePlace') return push('destination', { dest: 'plan' });
    if (id === 'local') return doIt('voicePreview');
    return;
  }
  if (['query', 'follow', 'unknown', 'citation'].includes(id)) {
    excerpts = [true, true];
    chat = [];
    start('ask');
    if (id === 'query') return push('sources');
    if (id === 'unknown') {
      view.q = missing;
      render();
      return;
    }
    send();
    if (id === 'citation') return push('citation', { idx: 0 });
    view.q = follow;
    render();
    return;
  }
  if (['theme', 'size', 'auto', 'access', 'proof'].includes(id)) {
    start('settings');
    return id === 'access' ? push('preference', { id: 'agents' }) : push(id);
  }
  if (id === 'change0' || id === 'change1' || id === 'changed' || id === 'inspect') {
    start('changes', make('changes', { idx: id === 'change1' ? 1 : 0, stale: id === 'changed' }));
    if (id === 'inspect') doIt('openChange');
  }
}
function closeOrUndo() {
  if (undo) {
    const step = undo;
    step();
    finish('Undone');
  }
}
function activate(i = cursor) {
  const it = picks[i];
  if (it) doIt(it.id);
}
function noteActions(i = cursor) {
  const id = picks[i]?.file;
  if (!id) return;
  highlight(i);
  if (notes[id].cloud) return push('cloud', { id });
  push('target', { id });
}
function doIt(cmd, el) {
  const [action, x] = cmd.split(':');
  const v = view,
    id = v.id;
  switch (action) {
    case 'layout':
      layout = x;
      if (view.kind !== 'quick') return openQuick();
      return render();
    case 'expand':
      layout = 'list';
      return render();
    case 'tab':
      return start(x);
    case 'try':
      return trial(x);
    case 'back':
      return back();
    case 'dismiss':
      return finish();
    case 'quick':
      return openQuick();
    case 'pick':
      return activate(+x);
    case 'action':
      return noteActions(+x);
    case 'activate':
      return activate();
    case 'clear':
      v.q = '';
      v.index = 0;
      return render();
    case 'scope':
      return push('scope', { library: v.scope });
    case 'library':
      stack.at(-1).scope = x;
      stack.at(-1).index = 0;
      return back();
    case 'open': {
      const dl = notes[x].cloud;
      chapter = x;
      notes[x].cloud = false;
      return finish(dl ? 'Sample downloaded and opened' : 'Opened ' + path(x), null, {
        matchText: v.kind === 'text' && v.q ? picks.find((i) => i.file === x)?.sub : null,
      });
    }
    case 'link':
      return saveNote(chapter, 'ref', notes[id].title, 'Linked ' + notes[id].title);
    case 'append':
      return push('append', { id });
    case 'create':
      return push('create', { q: v.q.replace(/^[>?]/, '').trim() });
    case 'confirmAdd':
      return saveDraft();
    case 'text':
      return push('text', { q: v.q.startsWith('>') ? '' : v.q, scope: v.scope });
    case 'headings':
      return push('headings');
    case 'head':
      return finish('Jumped to ' + x, null, { section: x });
    case 'finder':
      return push('finder', { id });
    case 'passage':
      return cross('passage');
    case 'speak':
      return push('spoken', { play: true });
    case 'edit':
      return push('edit', { mode: x });
    case 'speakDone':
      v.play = false;
      return push('edit', { mode: 'short', spoken: true });
    case 'shortPreview':
      v.preview = true;
      return render();
    case 'replace':
      return saveNote(chapter, 'passage', v.replacement, 'Replaced selection', { passage: true });
    case 'research':
      return push('helpResearch', { q: 'Tide times at the lagoon tomorrow' });
    case 'exampleSearch':
      v.sample = true;
      return render();
    case 'suggest':
      return ghost();
    case 'ghost':
      return finish('', null, { ghost: true });
    case 'accept':
      return saveNote(chapter, 'intro', notes[chapter].intro + nextLine(), 'Accepted suggestion', {
        doneLine: true,
      });
    case 'voice':
    case 'localVoice': {
      const local = action === 'localVoice' || isPrivate();
      return cross('voice', { play: true, format: local ? 'raw' : 'journal', dest: chapter, local });
    }
    case 'saveAs':
      return push('saveCommand', {
        format: v.format,
        dest: v.dest,
        local: v.local,
        q: v.format === 'list' ? 'Pack for tomorrow' : 'Log a shoot',
      });
    case 'remember':
      return remember();
    case 'shortcut':
      return cross('voice', {
        format: shortcuts[x].format,
        dest: shortcuts[x].dest,
        play: true,
        local: shortcuts[x].local,
      });
    case 'format':
      v.format = x;
      v.play = false;
      return render();
    case 'destination':
      v.play = false;
      return push('destination', { dest: v.dest });
    case 'place': {
      const capture = stack.at(-1);
      capture.dest = x;
      if (notes[x]?.dir.startsWith('Journal / ')) {
        capture.local = true;
        capture.format = 'raw';
      }
      return back();
    }
    case 'replay':
      v.play = !v.play;
      return render();
    case 'voicePreview':
      v.play = false;
      return push('voicePreview', { dest: v.dest, text: v.text, format: v.format, local: v.local });
    case 'flipSource':
      v.source = !v.source;
      return render();
    case 'storeVoice':
      return applyVoice();
    case 'openAdded': {
      const previous = chapter,
        revert = undo;
      chapter = v.addedTo;
      return finish(
        notice,
        revert
          ? () => {
              chapter = previous;
              revert();
            }
          : null,
        { addedTo: chapter }
      );
    }
    case 'ask':
    case 'askQuery':
      return cross('ask', {
        q: action === 'askQuery' ? v.q.replace(/^\?/, '').trim() : chat.length ? '' : question,
      });
    case 'sources':
      return push('sources');
    case 'send':
      return send();
    case 'pin':
    case 'float':
      v.kind = action === 'pin' ? 'pinned' : 'ask';
      return render();
    case 'prefill':
      v.q = el.dataset.text;
      return render();
    case 'cite':
      return push('citation', { idx: +x });
    case 'readSource': {
      const origin = chapter,
        source = quotes[v.idx];
      chapter = source.id;
      return finish(source.section, null, { evidence: source, origin });
    }
    case 'returnChat':
      chapter = v.origin;
      return cross('ask', { q: '' });
    case 'insertAnswer':
      return insertAnswer();
    case 'history':
      return cross('changes');
    case 'compare':
      return cross('changes', { idx: id === 'log' ? 1 : 0 });
    case 'revision':
      v.idx = +x;
      v.stale = false;
      v.refreshed = false;
      return render();
    case 'refresh':
      v.stale = false;
      v.refreshed = true;
      return render();
    case 'openChange':
      chapter = diffs[v.idx].id;
      return finish('Opened ' + label(chapter) + ' · Still in Inbox', null, {
        diff: v.idx,
        refreshed: v.refreshed,
      });
    case 'settings':
      return cross('settings');
    case 'proof':
    case 'explain':
    case 'theme':
    case 'size':
    case 'auto': {
      const newKind = action === 'auto' && isPrivate() ? 'explain' : action;
      const q = v.q.trim().replace(/^>\s*/, '').replace(/\?$/, '');
      const t = themeRequest(q),
        size = sizeRequest(q);
      if (scene === 'settings') push(newKind);
      else cross('settings', make(newKind));
      if (newKind === 'size' && size) preview = { size };
      if (newKind === 'theme' && t) preview = { skin: t };
      if (preview) render();
      return;
    }
    case 'beginProof':
      return push('proofReading');
    case 'endProof':
      return finish('Restored your reading setup');
    case 'chose':
      preview = { skin: x };
      return render();
    case 'applyPref':
      return applyPref();
    case 'pref':
      return scene === 'settings'
        ? push('preference', { id: x })
        : cross('settings', make('preference', { id: x }));
    case 'goto':
      v.id = x;
      return render();
    case 'undo':
      return closeOrUndo();
  }
}

const root = document.querySelector('.study');
root.addEventListener('click', (event) => {
  const el = event.target.closest('[data-do]');
  if (el) doIt(el.dataset.do, el);
  else if (event.target.closest('#reset')) reset();
  else if (event.target === $('layer') && view.kind !== 'reader') back();
});
root.addEventListener('change', (e) => {
  const el = e.target;
  if (el.id === 'skin') {
    settings.skin = el.value;
    preview = null;
    render();
  } else if (el.dataset.source != null) {
    excerpts[+el.dataset.source] = el.checked;
  }
});
root.addEventListener('input', (e) => {
  const el = e.target;
  switch (el.id) {
    case 'query':
      view.q = el.value;
      view.index = 0;
      $('choices').innerHTML = listContent();
      highlight(0);
      break;
    case 'prompt':
      view.q = el.value;
      root.querySelector('[data-do=send]').disabled = !view.q.trim() || !excerpts.some(Boolean);
      break;
    case 'textSize':
      preview = { size: Number(el.value) };
      $('pt').value = el.value + ' pt';
      tint();
      break;
    case 'draft':
    case 'name':
    case 'research':
      view.q = el.value;
      break;
  }
});
function nextTheme(delta) {
  const names = Object.keys(skins);
  preview = { skin: names[(names.indexOf(skin()) + delta + names.length) % names.length] };
  render();
}
document.addEventListener('keydown', (e) => {
  if (e.defaultPrevented || e.isComposing) return;
  const k = e.key,
    meta = e.metaKey || e.ctrlKey,
    v = view,
    t = e.target;
  const go = (f) => {
    e.preventDefault();
    f();
  };
  if (meta && k.toLowerCase() === 'k' && !e.shiftKey) {
    return go(() => (v.kind === 'quick' ? finish() : openQuick()));
  }
  if (!root.contains(t) && t !== document.body) return;
  if (t.id === 'skin' || t.tagName === 'SUMMARY') return;
  if (k === 'Escape' && v.kind === 'proofReading') return go(() => doIt('endProof'));
  if (k === 'Escape' && v.kind !== 'reader') return go(back);
  if (k === 'Escape' && v.kind === 'reader') return go(() => finish());
  if (v.kind === 'reader' && meta && k.toLowerCase() === 'z' && undo) return go(closeOrUndo);
  if (v.kind === 'reader' && v.ghost && k === 'Tab' && !e.shiftKey) return go(() => doIt('accept'));
  if (
    t.tagName === 'BUTTON' &&
    t.matches('.sheet button.row') &&
    ['ArrowUp', 'ArrowDown'].includes(k) &&
    view.kind !== 'changes'
  ) {
    const options = [...$('layer').querySelectorAll('button.row')];
    return go(() =>
      options[(options.indexOf(t) + (k === 'ArrowDown' ? 1 : -1) + options.length) % options.length].focus()
    );
  }
  if (k === 'Enter' && t.id === 'prompt' && !e.shiftKey) return go(send);
  if (k === 'Enter' && t.id === 'draft' && (v.kind === 'create' || meta)) return go(saveDraft);
  if (k === 'Enter' && t.id === 'name') return go(remember);
  if (k === 'Enter' && t.id === 'research') return go(() => doIt(v.sample ? 'dismiss' : 'exampleSearch'));
  if (v.kind === 'theme' && ['ArrowLeft', 'ArrowRight'].includes(k))
    return go(() => nextTheme(k === 'ArrowRight' ? 1 : -1));
  if (
    k === 'Enter' &&
    v.kind === 'changes' &&
    (t.dataset?.do?.startsWith('revision:') || t.classList.contains('primary'))
  )
    return go(() => doIt(v.stale ? 'refresh' : 'openChange'));
  if (k === 'Enter' && (t.id === 'textSize' || t.classList?.contains('paintChoice'))) return go(applyPref);
  if (v.kind === 'changes' && ['ArrowUp', 'ArrowDown'].includes(k))
    return go(() => doIt('revision:' + (v.idx ? 0 : 1)));
  if (t.id !== 'query') return;
  if (meta && k === 'Enter' && picks[cursor]?.file) return go(() => push('finder', { id: picks[cursor].file }));
  if (k === 'Enter') return go(() => activate());
  if (
    k === 'ArrowRight' &&
    !e.shiftKey &&
    !e.altKey &&
    !meta &&
    t.selectionEnd === t.value.length &&
    t.selectionStart === t.selectionEnd &&
    picks[cursor]?.file
  )
    return go(() => noteActions());
  if (
    k === 'ArrowLeft' &&
    !e.shiftKey &&
    !e.altKey &&
    !meta &&
    t.selectionStart === 0 &&
    t.selectionEnd === 0 &&
    stack.length
  )
    return go(back);
  if ((k === 'ArrowUp' || k === 'ArrowDown') && picks.length)
    return go(() => highlight((cursor + (k === 'ArrowDown' ? 1 : -1) + picks.length) % picks.length));
});
$('mac').classList.add('boot');
reset();
root.addEventListener('pointerdown', () => $('mac').classList.remove('boot'), { once: true });
