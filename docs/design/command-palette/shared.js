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
