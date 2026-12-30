// A self-contained study. No service, microphone, clipboard, storage or file access.
'use strict';

Object.assign(paths, {
  sun: 'M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5M17 12a5 5 0 1 1-10 0 5 5 0 0 1 10 0',
  moon: 'M20.5 15.3A9 9 0 0 1 8.7 3.5 9 9 0 1 0 20.5 15.3Z',
  photo: 'M4 4h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1M3 16l5-5 4 4 3-3 6 6M17 8a1.2 1.2 0 1 1-2.4 0A1.2 1.2 0 0 1 17 8',
  back: 'M20 12H4m7-7-7 7 7 7',
  undo: 'M4 9h10a6 6 0 0 1 0 12H9M9 4 4 9l5 5',
  save: 'M12 2 2 8l10 6 10-6-10-6ZM2 12l10 6 10-6M2 16l10 6 10-6',
  code: 'm7 7-5 5 5 5m10-10 5 5-5 5m-3-14-4 18',
});

const btn = (cmd, label, cls = '', attrs = '') =>
  `<button type="button" data-do="${cmd}" class="${cls}" ${attrs}>${label}</button>`;
const icon = (cmd, glyph, label, cls = '') =>
  btn(cmd, ic(glyph), 'icon ' + cls, `title="${label}" aria-label="${label}"`);
const flex = '<span class="grow"></span>';
const title = { journal: 'Night at the lagoon', plan: 'Shoot plan', log: 'Night watch', list: 'Print list' };
const question = 'Which shot did we pick for the print?';
const request = 'Add it to my print list with the photo and a link to the shoot plan.';
const excerpts = {
  plan: 'We chose frame 17. Both ridges are sharp, and the two green folds are still separate.',
  log: 'Frame 17. At midnight I used a 20 mm lens, 3 seconds and ISO 1600. By frame 29 the light had faded. A five-second exposure caught its reflection.',
};
const replies = {
  pick: 'We picked <strong>frame 17</strong>. Both ridges are sharp, and you can still see two folds of green light. We took it at midnight with a three-second exposure.',
  plan: 'The shoot plan says <strong>frame 17</strong>. Both ridges are sharp and the two folds of light are still separate.',
  log: 'Night watch lists the settings for frames 17 and 29. It doesn’t say which one we picked.',
  why: 'By frame 29 the light had faded. The five-second exposure caught the reflection in the water.',
  settings: 'At midnight we used a <strong>20 mm lens</strong>, a three-second exposure and ISO 1600.',
  missing: 'I couldn’t find that in the passages I read. Try asking about the camera settings or the print.',
  limited: 'I only have the passages you chose. I’d need to look in Iceland to find a photo and the print list.',
};
const shots = {
  17: { name: 'The ridge', note: 'Two folds of light above the south shore.', source: 'plan', filename: 'frame-17' },
  29: { name: 'Still water', note: 'The last reflection under the east peak.', source: 'log', filename: 'frame-29' },
};
const scenes = [
  ['ask', 'Ask', 'ask', 'Start with the answer', 'Open a source to check a detail. Try a follow-up, then use the microphone to turn the answer into an edit. This example starts with permission to search the Iceland library.', [['start', 'Start at ⌘K'], ['manual', 'Choose passages'], ['missing', 'No evidence']]],
  ['inspector', 'Inspector', 'pane', 'Keep your place', 'The question stays beside the exact passage you opened. Switch sources, then return to the journal. The smaller layout gives each side its own turn.', [['source:plan', 'Shoot plan'], ['source:log', 'Night watch'], ['backToAsk', 'Back to ⌘K']]],
  ['voice', 'Voice', 'sound', 'Say what comes next', '“It” means the frame you just chose. Speak a follow-up or start in the editor. Only the transcript joins the conversation. Local dictation stays available in the same place.', [['scene:voice', 'Follow-up'], ['standalone', 'From the editor'], ['local', 'Dictate locally']]],
  ['photo', 'Photo', 'photo', 'Ask only when it matters', 'Two versions match. Pick the one you meant or continue without it. Both thumbnails stay on the Mac. Neon Ink can build the image link from your choice.', [['scene:photo', 'Two matches'], ['noPhoto', 'Skip the photo']]],
  ['review', 'Review', 'write', 'Read the change in place', 'Check the exact destination, image and link. Nothing changes until you apply. If the note has changed since the preview, compare again. One Undo takes back the insertion.', [['scene:review', 'Preview'], ['changed', 'A newer edit'], ['offline', 'Access paused']]],
  ['reuse', 'Reuse', 'save', 'Keep the steps', 'Name a command, then try it on a different frame. The new selection supplies the caption, photo and source. Each run asks for its own access and ends at a preview.', [['scene:reuse', 'Name the command'], ['replay', 'Try frame 29']]],
];

let s;
let book;
let generation = 0;
let command = '';
const service = 'Codex · GPT-6 Luna';
const pair = (q = question, answer = 'pick', sources = ['plan', 'log']) => ({ q, answer, sources });

function fresh() {
  return {
    view: 'ask', doc: 'journal', home: 'journal', dock: false, sources: ['plan', 'log'],
    thread: [pair()], text: '', access: 'library', frame: 17, crop: 'wide',
    markup: false, input: request, origin: 'ask',
  };
}

function scene(name) {
  book = { prints: [], updated: false, localText: '', offsets: {} };
  s = fresh();
  switch (name) {
    case 'start':
      s.thread = [];
      s.access = 'none';
      s.view = 'quick';
      break;
    case 'manual':
      s.view = 'passages';
      s.text = question;
      s.access = 'passages';
      s.thread = [];
      break;
    case 'missing':
      s.thread.push(pair('Who took the photo?', 'missing'));
      break;
    case 'inspector':
      s.doc = 'plan';
      s.dock = true;
      break;
    case 'voice':
      s.view = 'voice';
      break;
    case 'photo':
    case 'review':
    case 'changed':
    case 'offline':
    case 'reuse':
      s.doc = 'list';
      s.view = name;
      book.updated = name === 'changed';
      if (name === 'reuse') book.prints.push({ number: 17, crop: 'wide' });
      if (name === 'offline') endAccess();
      break;
  }
  render(name === 'start' ? 'find' : '');
}

function group() {
  if (s.view === 'ask' && s.dock) return 'inspector';
  if (['changed', 'offline', 'applied'].includes(s.view)) return 'review';
  if (['saved', 'again'].includes(s.view)) return 'reuse';
  if (s.view === 'local') return 'voice';
  return scenes.some(([id]) => id === s.view) ? s.view : 'ask';
}

function controls() {
  const active = group();
  const i = scenes.findIndex(([id]) => id === active);
  const [, , , heading, copy, trials] = scenes[i];
  $('scenes').innerHTML = scenes.map(([id, name, glyph]) =>
    btn('scene:' + id, ic(glyph) + name, '', id === active ? 'aria-current="step"' : '')).join('');
  const dark = $('mac').dataset.theme === 'Neon';
  $('options').innerHTML = icon('theme', dark ? 'sun' : 'moon', dark ? 'Try Paper' : 'Try Neon') +
    icon('reset', 'redo', 'Reset study');
  $('trials').innerHTML = trials.map(([cmd, label]) => btn(cmd, label, 'trial')).join('') + flex +
    `<span class="pager">${i ? icon('scene:' + scenes[i - 1][0], 'l', 'Previous mockup') : ''}
      <span>${i + 1} of ${scenes.length}</span>${i + 1 < scenes.length ?
        icon('scene:' + scenes[i + 1][0], 'r', 'Next mockup') : icon('reset', 'redo', 'Start over')}</span>`;
  $('caption').innerHTML = `<h2>${heading}</h2><p>${copy}</p>`;
  $('trace').innerHTML = steps(active).map(([who, what]) =>
    `<li><b>${who}</b><span>${what}</span></li>`).join('');
}

function imageForShot(crop = s.crop, number = s.frame) {
  return `<div class="picture ${crop} frame${number}" role="img" aria-label="${shots[number].note}"></div>`;
}

function entry(number, crop, proposed = false) {
  const shot = shots[number];
  const name = title[shot.source];
  const path = 'Photos/' + shot.filename + '-' + crop + '.jpg';
  if (proposed && s.markup && s.view === 'review') {
    return `<pre>### ${shot.name} · Frame ${number}

${shot.note}
${crop === 'none' ? '' : '![Northern lights](' + path + ')\n'}[${name}](${name.replace(' ', '%20')}.md)</pre>`;
  }
  return `<h3>${shot.name} · Frame ${number}</h3><p>${shot.note}</p>
    ${crop !== 'none' ? imageForShot(crop, number) : ''}
    ${btn('peek:' + shot.source, ic('link') + name, 'inline-link')}`;
}

function reader() {
  if (s.doc === 'list') {
    const adding = ['review', 'changed'].includes(s.view);
    return `<article class="page prints"><h2>Print list</h2>
      <p>Small prints for the winter show. Leave a white border on each.</p>
      ${book.updated ? '<p class="retained">Mara added a second print for the lobby.</p>' : ''}
      ${book.prints.map(({ number, crop }) => '<div class="inserted">' + entry(number, crop) + '</div>').join('')}
      ${adding ? `<div class="proposed"><div class="addition">${ic('add')} Proposed addition</div>
         ${entry(s.frame, s.crop, true)}</div>` : ''}
    </article>`;
  }
  const log = s.doc === 'log';
  const journal = s.doc === 'journal';
  return `<article class="page ${journal ? 'journal' : 'evidence'}">
    ${journal ? imageForShot('wide', 17) : ''}
    <h2>${title[s.doc]}</h2>
    ${journal ? `<p>The ice turned blue before the sky did. We walked down to the south shore, where the two peaks frame a low pass.</p>
      <h3>After midnight</h3><p>We switched off our headlamps. A ribbon of green light stretched over the ridge and folded back on itself.</p>
      ${book.localText ? `<p class="dictated">${esc(book.localText)}</p>` : ''}` :
      `<p>${log ? 'A faint stripe of light appeared above the west peak. We started with the longer lens.' :
        'From the south shore the peaks line up. Set the tripod low enough to catch both ridges in the water.'}</p>
      <h3>${log ? 'The midnight exposure' : 'For the center print'}</h3>
      <p><mark>${excerpts[s.doc]}</mark></p>
      <p>${log ? 'Frame 29 · Still water. The last reflection under the east peak.' :
        'Leave a white border and check the crop against the smaller print.'}</p>
      ${imageForShot('wide', 17)}`}
  </article>`;
}

function canOpenQuick() {
  return !s.peek && ['ask', 'read', 'saved', 'applied'].includes(s.view);
}

function chrome() {
  const active = s.view === 'ask' && s.dock;
  const canMove = canOpenQuick();
  return `<header class="toolbar">
    <div class="tools"><span class="traffic" aria-hidden="true"><i></i><i></i><i></i></span>
      ${active && s.doc !== s.home ? icon('backToAsk', 'back', 'Return to ' + title[s.home]) : ''}</div>
    <div class="doc-title"><strong>${title[s.doc]}</strong><span>Iceland</span></div>
    <div class="tools">${canMove ? btn('quick', key('⌘K'), 'shortcut', 'aria-label="Quick Open" title="Quick Open"') +
      (s.view === 'read' ? icon('dock', 'pane', 'Open conversation in inspector') : '') : ''}
    </div>
  </header>`;
}

function panelHeader(label, back, close) {
  return `<div class="bar">${back ? icon(back, 'back', 'Back') : ''}<b>${label}</b>${flex}
    ${close ? icon(close, 'close', 'Close') : ''}</div>`;
}

function scopeButton() {
  const label = { library: 'Iceland', passages: 'Passages', none: 'Choose access' }[s.access];
  return btn('scope', ic(s.access === 'library' ? 'folder' : 'lock') + label, 'scope', 'title="What can Codex use?"');
}

function composer() {
  return `<form id="compose" class="prompt">
      <input id="message" autocomplete="off" aria-label="Ask or give an instruction"
        placeholder="${s.thread.length ? 'Ask or give an instruction…' : 'Ask about your notes…'}" value="${esc(s.text)}">
      ${icon('mic', 'mic', 'Speak a follow-up', 'speak')}
      <button class="icon send" type="submit" aria-label="Send message" ${s.text.trim() ? '' : 'disabled'}>${ic('arrow')}</button>
    </form>`;
}

function thread() {
  const latest = s.thread.at(-1);
  const lines = s.thread.map(({ q, answer, sources }) =>
    `<div class="turn">
      <h2>${esc(q)}</h2>
      <p>${replies[answer]}</p>
      <div class="sources">${sources.map((id, idx) =>
        btn('source:' + id, `<span>${idx + 1}</span> ${title[id]} ${ic('go')}`, 'citation',
          `aria-pressed="${s.dock && s.doc === id}"`)).join('')}</div>
    </div>`).join('');
  const suggestions = !latest ?
    btn('sample', question, 'hint') :
    latest.answer === 'limited' ? btn('expand', 'Review library access', 'hint') :
    s.access === 'library' && latest.answer === 'pick' ?
    btn('why', 'Why not frame 29?', 'hint') + btn('mic', ic('sound') + 'Add it by voice', 'hint') :
    btn('againAsk', latest.answer === 'settings' ? 'Who took the photo?' : 'What lens did we use?', 'hint');
  const split = s.dock;
  return `<section class="chat ${s.dock ? 'docked' : 'sheet'}" aria-label="Ask">
    <div class="bar">
      <b class="ask-title">${ic('ask')}Ask</b>${scopeButton()}${flex}
      <span class="provider" title="GPT-6 Luna">Codex</span>
      ${split ? icon('backToAsk', 'open', 'Return to Quick Open') :
        icon('dock', 'pane', 'Continue in inspector')}
      ${icon('dismiss', 'close', 'End conversation')}
    </div>
    <div class="history">${lines || '<p>What would you like to know?</p>'}
      <div class="follow">${suggestions}</div>
    </div>
    ${composer()}
  </section>`;
}

function quick() {
  return `<section class="sheet quick" aria-label="Quick Open">
    <div class="bar">${ic('find')}<input id="find" value="" aria-label="Quick Open" placeholder="Find a note or type ? to ask" autocomplete="off">
      ${icon('dismiss', 'close', 'Close Quick Open')}</div>
    <div class="list" id="matches">${matches('')}</div>
    <div class="bottom" id="searchHint">${ic('lock')} Search stays on this Mac.</div>
  </section>`;
}

function matches(value) {
  const ask = value.trimStart().startsWith('?');
  const items = [];
  if (!ask) {
    if (command && command.toLowerCase().includes(value.toLowerCase())) {
      items.push(btn('replay', ic('save') + esc(command) + flex + '<small>Saved command</small>', 'result'));
    }
    for (const [id, name] of Object.entries(title)) {
      if (name.toLowerCase().includes(value.toLowerCase()))
        items.push(btn('note:' + id, ic('paper') + name + flex + '<small>Iceland</small>', 'result'));
    }
  }
  const q = value.trimStart().replace(/^\?/, '').trim();
  const label = q ? 'Ask “' + esc(q) + '”' : 'Ask my notes';
  const hint = $('searchHint');
  if (hint) {
    hint.textContent = ask && s.access === 'library'
      ? 'Review your question before sending it to the Iceland conversation.'
      : items.length || ask ? 'Search stays on this Mac.' : 'Choose Ask to draft a question. Nothing has been sent.';
  }
  if (!ask && !items.length && value) items.push('<p class="empty-result">No matching notes</p>');
  items.push(btn('prepare', ic('ask') + `<span>${label}</span>` + flex + key('?'), 'result'));
  if (!value) items.push(btn('standalone', ic('mic') + 'Write by Voice' + flex, 'result'));
  return items.join('');
}

function sharing() {
  const existing = s.access === 'library';
  const prompt = s.text.trim();
  const askNow = Boolean(prompt);
  return `<section class="sheet">
    ${panelHeader('Sharing with Codex', s.back || 'returnThread')}
    <div class="inner">
      <h2>${existing ? 'Searching Iceland' : 'How would you like to search?'}</h2>
      ${!existing && s.text ? `<p class="quoted">${esc(s.text)}</p>` : ''}
      <p>For this conversation, Codex can search <b>Iceland</b>. Your questions, matching note titles and passages go to OpenAI. You’ll review any changes first.</p>
      <p class="muted">${service}. ChatGPT plan limits apply.</p>
      ${existing ? '<p>Stop sharing to end this conversation. This won’t recall text you’ve already sent.</p>' : ''}
    </div>
    <div class="bottom actions">
      ${existing ? btn('revoke', 'Stop sharing', 'secondary') + flex + btn('returnThread', 'Done', 'primary') :
        btn('passages', 'Choose passages', 'secondary') + flex +
          btn('allow', askNow ? 'Search Iceland' : 'Use Iceland', 'primary')}
    </div>
  </section>`;
}

function passages() {
  const data = Object.entries(excerpts).map(([id, line]) =>
    `<label class="passage"><input type="checkbox" value="${id}" ${s.sources.includes(id) ? 'checked' : ''}>
      <span><b>${title[id]}</b>${line}</span></label>`).join('');
  return `<section class="sheet">
    ${panelHeader('Choose passages', s.thread.length ? 'returnThread' : 'expand')}
    <div class="inner">
      <h2>${esc(s.text.trim() || 'Which passages should I use?')}</h2>
      <p class="muted">${service}. Only your question and the checked passages go to OpenAI. ChatGPT plan limits apply.</p>
      ${data}
    </div>
    <div class="bottom actions">${btn('returnThread', 'Cancel', 'secondary') + flex +
      btn('sendPassages', s.text.trim() ? 'Ask Codex' : 'Use passages', 'primary', s.sources.length ? '' : 'disabled')}</div>
  </section>`;
}

function working() {
  return `<section class="sheet waiting">
    ${panelHeader('Ask · Iceland')}
    <div class="inner"><h2>${esc(s.text)}</h2>
    <p role="status"><span class="pulse"></span><span id="progress">${s.access === 'library' ? 'Searching Iceland…' : 'Reading the passages you chose…'}</span></p></div>
    <div class="bottom">${flex + btn('stop', 'Stop', 'secondary')}</div>
  </section>`;
}

function waveform() {
  const bars = Array.from({ length: 98 }, (_, i) => {
    const h = Math.sin(i * 0.14) ** 2 * 19 + Math.cos(i * 0.35) ** 4 * 18 + 3;
    return `<i style="--amp:${(h * (0.34 + 0.66 * Math.cos(i * 2.8) ** 2)).toFixed(1)}px;--t:${(-i * 0.147).toFixed(2)}s"></i>`;
  });
  return `<div class="wave" aria-hidden="true">${bars.join('')}</div>`;
}

function voice() {
  const local = s.view === 'local';
  const standalone = s.origin === 'editor';
  const label = local ? 'Dictate on This Mac' : standalone ? 'Write by Voice' : 'Voice follow-up';
  return `<section class="sheet voice">
    ${panelHeader(label, 'cancelVoice')}
    <div class="inner">
      <div class="record"><span>${ic('mic')} Sample transcript</span> 0:08</div>
      ${waveform()}
      <textarea id="spoken" aria-label="Edit sample transcript" rows="${standalone ? 4 : 3}">${esc(s.input)}</textarea>
      <p class="muted">${local ? 'The words go straight into your note. Nothing is sent.' :
        standalone ? 'To find the photo, share this transcript and let Codex search Iceland. Audio stays on your Mac.' :
        s.access === 'library' ? 'Codex receives the transcript and can look up matching titles and passages in Iceland. Audio stays on this Mac.' :
        'Review what to share with Codex next. Your audio stays on this Mac.'}</p>
    </div>
    <div class="bottom actions">${btn('cancelVoice', 'Cancel', 'secondary') + flex +
      btn('speak', local ? 'Insert text' : standalone || s.access !== 'library' ? 'Review access' : 'Send to Codex', 'primary')}</div>
  </section>`;
}

function photos() {
  const choice = (id, name, size) => btn('pick:' + id, '<div class="thumb">' + imageForShot(id) + '</div>' +
    `<span>${name} ${s.crop === id ? ic('check') : ''}</span><small>${size}</small>`,
    'choice', `aria-pressed="${id === s.crop}"`);
  return `<section class="sheet">
    ${panelHeader('Add to Print list', 'returnToRequest')}
    <div class="inner">
      <h2>Which version of frame ${s.frame}?</h2>
      <div class="choices">${choice('wide', 'Full frame', '4200 × 1440') + choice('square', 'Square crop', '1440 × 1440')}</div>
      <p class="muted">${ic('lock')} Photos stay on this Mac. Neon Ink adds a link to the file you choose.</p>
    </div>
    <div class="bottom actions">${btn('noPhoto', 'Leave photo out', 'secondary') + flex + btn('preview', 'Preview edit', 'primary')}</div>
  </section>`;
}

function reviewBar() {
  const changed = s.view === 'changed';
  return `<section class="editbar">
    <div class="review-head"><b>${changed ? 'Print list changed' : 'Add to Print list'}</b>${flex}
      ${changed ? '' : btn('markup', ic('code') + (s.markup ? 'Rendered' : 'Markdown'), 'quiet') + btn('photo', ic('photo') + 'Photo', 'quiet')}</div>
    ${changed ? '<p>Mara added a line while you were working. Check the new version before adding your print.</p>' : ''}
    <div class="actions">${btn('discard', 'Cancel', 'secondary') + flex +
      btn(changed ? 'preview' : 'apply', changed ? 'Check new version' : 'Add to note', 'primary')}</div>
  </section>`;
}

function applied() {
  const saved = s.view === 'saved';
  return `<section class="editbar">
    <div class="review-head">${ic('check')}<b>${saved ? 'Saved in Quick Open' :
      book.localText && s.doc === 'journal' ? 'Text inserted' : 'Added to Print list'}</b>${flex}${icon('dismiss', 'close', 'Close confirmation')}</div>
    <div class="actions">${btn('undo', ic('undo') + 'Undo edit', 'secondary') + flex +
      (book.localText && s.doc === 'journal' ? btn('dismiss', 'Done', 'primary') :
        command ? btn('replay', 'Try another frame', 'primary') : btn('reuse', 'Save as command', 'primary'))}</div>
  </section>`;
}

function save() {
  return `<section class="sheet">
    ${panelHeader('Save as command', 'returnApplied')}
    <form id="save">
      <div class="inner">
        <label class="name">Command name<input id="name" maxlength="44" value="${esc(command || 'Prepare a print')}" autocomplete="off"></label>
        <ol class="recipe">
          <li>${ic('paper')}Use the selected frame from a note</li>
          <li>${ic('photo')}Choose a photo and link to its source</li>
          <li>${ic('write')}Preview the addition to Print list</li>
        </ol>
        <p class="muted">Only the steps and destination are saved on this Mac. Each run starts with a fresh selection and checks access again.</p>
      </div>
      <div class="bottom actions">${btn('returnApplied', 'Cancel', 'secondary') + flex}
        <button class="primary" type="submit">Save command</button></div>
    </form>
  </section>`;
}

function again() {
  return `<section class="sheet">
    ${panelHeader('Saved command', 'dismiss')}
    <div class="inner">
      <h2>${esc(command)}</h2>
      <p class="quoted">Frame 29 · Still water. The last reflection under the east peak.</p>
      <p>Use the selection from <b>Night watch</b> for a new entry in <b>Print list</b>?</p>
      <p class="muted">${service}. This run sends the selection and matching passages from Iceland to OpenAI. ChatGPT plan limits apply.</p>
    </div>
    <div class="bottom actions">${btn('dismiss', 'Cancel', 'secondary') + flex + btn('run', 'Run once', 'primary')}</div>
  </section>`;
}

function paused() {
  return `<section class="sheet">
    ${panelHeader('Iceland', '', 'dismiss')}
    <div class="inner"><h2>Sharing is off</h2>
    <p>The conversation has ended. Your notes are unchanged. You can still find notes and dictate on this Mac.</p></div>
    <div class="bottom actions">${btn('local', 'Dictate locally', 'secondary') + flex + btn('quick', 'Find a note', 'primary')}</div>
  </section>`;
}

function content() {
  const views = {
    quick, ask: thread, sharing, passages, working, voice, local: voice, photo: photos,
    review: reviewBar, changed: reviewBar, applied, reuse: save, saved: applied, again, offline: paused,
  };
  const docked = s.view === 'ask' && s.dock;
  const editing = ['review', 'changed', 'applied', 'saved'].includes(s.view);
  const floating = !docked && !editing && s.view !== 'read';
  const panel = views[s.view]?.() || '';
  const doc = reader();
  return chrome() +
    `<div class="workspace ${docked ? 'split' : ''} ${s.reading ? 'reading' : ''} ${editing ? 'editing' : ''}">
      <div class="document" ${floating ? 'inert' : ''}>${doc}
        ${docked ? btn('switch', ic('ask') + 'Conversation', 'switch') : ''}
        ${s.view === 'read' ? btn(s.peek ? 'unpeek' : 'resume', ic(s.peek ? 'back' : 'ask') +
          (s.peek ? (s.peek === 'review' ? 'Back to preview' : 'Back to Print list') : s.earlier ? 'Continue earlier conversation' :
            s.thread.length || s.text ? 'Continue conversation' : 'Ask my notes'), 'resume') : ''}
      </div>
      ${docked ? `<aside>${btn('switch', ic('paper') + 'Show ' + title[s.doc], 'switch')}${panel}</aside>` :
        panel ? `<div class="layer ${editing ? 'edits' : ''} ${s.view}">${panel}</div>` : ''}
    </div>`;
}

function render(focus = '', status = '') {
  const active = document.activeElement;
  const old = active?.dataset?.do;
  const wasInside = $('window').contains(active);
  controls();
  $('window').innerHTML = content();
  $('announce').textContent = status;
  const history = document.querySelector('.history');
  if (history) history.scrollTop = history.scrollHeight;
  const doc = document.querySelector('.document');
  const note = s.doc;
  const offsets = book.offsets;
  const added = (note === 'list' && ['review', 'applied', 'saved'].includes(s.view) &&
      (!book.updated || book.prints.length > 1)) ||
    (note === 'journal' && s.view === 'applied' && book.localText);
  doc.scrollTop = added ? doc.scrollHeight : offsets[note] || 0;
  doc.addEventListener('scroll', () => {
    if (doc.isConnected && doc.clientWidth && !doc.inert) offsets[note] = doc.scrollTop;
  });
  const previous = old && (wasInside ? $('window') : document).querySelector(`[data-do="${old}"]`);
  const fallback = Array.from(document.querySelectorAll('.bar b, .editbar b, .page h2'))
    .find(el => el.offsetWidth && !el.closest('[inert]') && (el.closest('.bar, .editbar') || !document.querySelector('.editbar')));
  if (fallback) fallback.tabIndex = -1;
  const requested = $(focus);
  const target = requested?.offsetWidth ? requested :
    previous?.offsetWidth ? previous : wasInside ? fallback : null;
  target?.focus({ preventScroll: true });
  if (focus === 'name') requested?.select();
}

function change(view, focus, status) {
  if (view === 'ask') s.earlier = false;
  s.view = view;
  render(focus, status);
}

function endAccess() {
  s.thread = [];
  s.access = 'none';
  s.text = '';
  s.input = '';
  s.pending = '';
  s.dock = false;
  s.reading = false;
}

function ask(value) {
  const q = value.trim();
  if (!q) return;
  s.text = q;
  if (s.access === 'none') {
    s.back = s.view === 'voice' ? 'voice' : 'returnThread';
    return change('sharing');
  }
  if (s.access === 'passages') return change('passages');
  start(q);
}

function start(q) {
  const sources = s.access === 'passages' ? [...s.sources] : ['plan', 'log'];
  const add = /\b(add|link|include|insert|append|put)\b/i.test(q);
  const why = /29|why not|other (shot|frame)/i.test(q);
  const settings = /exposure|time|settings|lens|midnight|iso/i.test(q);
  const pick = /\b(shot|frame|pick|print|chose|choose|chosen|which)\b/i.test(q);
  const needLog = why || settings;
  const answer = needLog && sources.includes('log') ? (why ? 'why' : 'settings') :
    !needLog && pick ? (sources.length === 2 ? 'pick' : sources[0]) : 'missing';
  const used = needLog && sources.includes('log') ? ['log'] : sources;
  const ticket = ++generation;
  s.text = q;
  change('working', '', 'Looking for passages');
  setTimeout(() => {
    if (ticket === generation && $('progress')) $('progress').textContent =
      add && s.access === 'library' ? 'Looking for the photo…' : `Reading ${used.map(id => title[id]).join(' and ')}…`;
  }, 600);
  setTimeout(() => {
    if (ticket !== generation || s.view !== 'working') return;
    s.text = '';
    if (add && s.access === 'library') {
      s.frame = /29/.test(q) ? 29 : 17;
      s.lastDoc = s.doc;
      s.doc = 'list';
      s.input = q;
      s.crop = 'wide';
      s.markup = false;
      change('photo', '', 'Two versions found');
    } else {
      // A spoken question becomes its own conversation until explicitly closed.
      if (s.origin === 'editor') s.origin = 'ask';
      if (add) s.pending = q;
      s.thread.push(pair(q, add ? 'limited' : answer, add ? [] : used));
      change('ask', 'message', 'Answer ready');
    }
  }, 1400);
}

// The editor and a saved command get fresh access. The sample notebook survives both.
function isSeparateRun() {
  return ['command', 'editor', 'local'].includes(s.origin);
}

function separateRun(origin) {
  // A confirmation can start another command before the first one is dismissed.
  const caller = isSeparateRun() ? s.previous : s;
  const leadsBack = ['quick', 'saved', 'applied'].includes(s.view);
  const previous = leadsBack && caller && (caller.thread.length || caller.text) ?
    { ...caller, view: s.view === 'quick' && s.beforeQuick === 'ask' ? 'ask' : 'read' } : null;
  s = { ...fresh(), origin, thread: [], access: 'none', previous };
}

function finishSeparateRun() {
  if (!isSeparateRun()) return;
  endAccess();
  if (s.previous) s = s.previous;
  else s.origin = 'ask';
}

function leaveRun(status, cancelled = false) {
  const destination = s.doc;
  const goBack = cancelled && s.previous?.view === 'ask';
  finishSeparateRun();
  if (goBack) return returnThread();
  if (!cancelled) s.doc = destination;
  s.dock = false;
  s.reading = false;
  change('read', '', status);
}

function beginVoice(origin) {
  if (origin === 'editor' || origin === 'local') {
    separateRun(origin);
    s.input = origin === 'local' ? 'I want to come back when the lagoon freezes.' :
      'Find the shot we chose for the print. Add it to my print list with the photo and a link to the shoot plan.';
  } else {
    s.origin = origin;
  }
  change(origin === 'local' ? 'local' : 'voice');
}

function returnThread() {
  s.reading = false;
  change('ask', 'message');
}

function backToAsk() {
  s.doc = s.home;
  s.dock = false;
  s.reading = false;
  s.peek = false;
  change('ask', 'message');
}

function follow(id) {
  book.offsets[id] = 0;
  s.doc = id;
  s.dock = true;
  s.reading = true;
  change('ask', '', title[id] + ' opened at the source');
}

function preview() {
  s.priorCrop = '';
  s.doc = 'list';
  s.markup = false;
  change('review', '', 'Preview ready. No changes saved.');
}

function runAction(cmd) {
  if (cmd !== 'theme') ++generation; // A jump or cancellation retires the staged reply.
  const [action, value] = cmd.split(':');
  switch (action) {
    case 'scene': return scene(value);
    case 'theme':
      $('mac').dataset.theme = $('mac').dataset.theme === 'Neon' ? 'Paper' : 'Neon';
      controls();
      document.querySelector('[data-do="theme"]').focus({ preventScroll: true });
      return;
    case 'reset':
      command = '';
      $('mac').dataset.theme = 'Neon';
      return scene('ask');
    case 'start': case 'manual': case 'missing': case 'changed': case 'offline': return scene(action);
    case 'quick':
      if (s.view === 'working') return;
      s.beforeQuick = s.view;
      return change('quick', 'find');
    case 'note':
      finishSeparateRun();
      s.doc = value;
      s.home = value;
      s.dock = false;
      s.peek = false;
      return change('read');
    case 'prepare': {
      finishSeparateRun();
      const query = $('find').value.trimStart().replace(/^\?/, '').trim();
      s.origin = 'typed';
      s.reading = false;
      s.dock = false;
      s.doc = s.home;
      if (query && s.access !== 'library') return ask(query);
      if (query) s.text = query;
      return backToAsk();
    }
    case 'returnThread': return returnThread();
    case 'resume': case 'backToAsk': return backToAsk();
    case 'expand':
      if (s.view === 'ask') s.text = s.pending;
      s.back = 'returnThread';
      return change('sharing');
    case 'scope':
      s.back = 'returnThread';
      return change(s.access === 'passages' ? 'passages' : 'sharing');
    case 'allow':
      s.access = 'library';
      return s.text.trim() ? start(s.text) : returnThread();
    case 'revoke':
      s.previous = null;
      endAccess();
      return change('offline');
    case 'passages': return change('passages');
    case 'sendPassages':
      s.sources = Array.from(document.querySelectorAll('.passage input:checked'), box => box.value);
      if (!s.sources.length) return;
      s.access = 'passages';
      return s.text.trim() ? start(s.text) : returnThread();
    case 'sample': return ask(question);
    case 'why': return ask('Why not frame 29?');
    case 'againAsk':
      return ask(s.thread.at(-1)?.answer === 'settings' ? 'Who took the photo?' : 'What lens did we use?');
    case 'source': return follow(value);
    case 'switch':
      s.reading = !s.reading;
      return render();
    case 'dock':
      if (s.dock && s.view === 'ask') return backToAsk();
      s.dock = true;
      s.reading = false;
      return change('ask', 'message');
    case 'stop':
      if (s.origin === 'editor') return runAction('returnToRequest');
      s.reading = false;
      return change('ask', 'message', 'Stopped');
    case 'mic':
      s.input = s.text.trim() || (s.thread.length ? request : question);
      return beginVoice('ask');
    case 'voice':
      s.text = '';
      return change('voice');
    case 'local': case 'standalone': return beginVoice(action === 'local' ? 'local' : 'editor');
    case 'cancelVoice':
      return s.origin === 'ask' ? returnThread() : leaveRun('', true);
    case 'speak':
      if (!s.input.trim()) return;
      if (s.view === 'local') {
        book.localText = s.input;
        return change('applied', '', 'Text inserted');
      }
      return ask(s.input);
    case 'returnToRequest':
      if (s.priorCrop) {
        s.crop = s.priorCrop;
        s.priorCrop = '';
        return change('review');
      }
      if (s.origin === 'editor') {
        const transcript = s.input;
        endAccess();
        s.input = transcript;
      }
      if (s.origin === 'command') {
        endAccess();
        s.doc = 'log';
        return change('again');
      }
      s.doc = s.lastDoc || s.home;
      if (s.origin === 'typed') {
        s.text = s.input;
        return returnThread();
      }
      return change('voice');
    case 'pick':
      s.crop = value;
      return render();
    case 'noPhoto': s.crop = 'none'; return preview();
    case 'photo':
      s.priorCrop = s.crop;
      if (s.crop === 'none') s.crop = 'wide';
      return change('photo');
    case 'preview': return preview();
    case 'markup':
      s.markup = !s.markup;
      return render();
    case 'peek':
      s.peek = s.view;
      s.doc = value;
      return change('read');
    case 'unpeek':
      s.doc = 'list';
      s.view = s.peek;
      s.peek = false;
      return render();
    case 'apply':
      if (s.view !== 'review' || s.access !== 'library') return;
      book.prints.push({ number: s.frame, crop: s.crop });
      if (s.origin === 'command' || s.origin === 'editor') endAccess();
      s.markup = false;
      return change('applied', '', 'Added to Print list');
    case 'undo':
      if (book.localText && s.doc === 'journal') book.localText = '';
      else book.prints.pop();
      return leaveRun('One edit undone');
    case 'discard':
      return leaveRun('Edit discarded');
    case 'reuse': return change('reuse', 'name');
    case 'returnApplied': return change('applied');
    case 'replay':
      command ||= 'Prepare a print';
      separateRun('command');
      s.frame = 29;
      s.doc = s.home = 'log';
      return change('again');
    case 'run':
      s.access = 'library';
      s.doc = 'list';
      return change('photo');
    case 'hide':
      s.dock = false;
      return change('read');
    case 'dismiss':
      if (s.view === 'quick') {
        if (s.beforeQuick === 'ask') return returnThread();
        return change(s.beforeQuick || 'read');
      }
      if (s.view === 'ask') {
        endAccess();
        if (s.previous) {
          s = s.previous;
          s.earlier = true;
        }
      }
      return leaveRun('', s.view === 'again');
  }
}

$('study').addEventListener('click', (event) => {
  const button = event.target.closest('button[data-do]');
  if (button) runAction(button.dataset.do);
});
$('window').addEventListener('input', ({ target }) => {
  if (target.id === 'message') {
    s.text = target.value;
    document.querySelector('.send').disabled = !s.text.trim();
  }
  if (target.id === 'find') $('matches').innerHTML = matches(target.value);
  if (target.id === 'spoken') {
    s.input = target.value;
    document.querySelector('[data-do="speak"]').disabled = !s.input.trim();
  }
  if (target.id === 'name') document.querySelector('#save button[type=submit]').disabled = !target.value.trim();
  if (target.type === 'checkbox') {
    document.querySelector('[data-do="sendPassages"]').disabled = !document.querySelector('.passage input:checked');
  }
});
$('window').addEventListener('submit', (event) => {
  event.preventDefault();
  if (event.target.id === 'save') {
    command = $('name').value.trim();
    if (command) change('saved', '', 'Command saved');
  } else {
    s.origin = 'typed';
    ask(s.text);
  }
});

const escapeActions = {
  working: 'stop', passages: 'returnThread', voice: 'cancelVoice', ask: 'hide',
  local: 'cancelVoice', photo: 'returnToRequest', review: 'discard', changed: 'discard', reuse: 'returnApplied',
};
document.addEventListener('keydown', (event) => {
  if (event.isComposing || event.defaultPrevented || event.target.closest('.notes')) return;
  const free = canOpenQuick();
  if (event.key === 'Escape') {
    if (s.view === 'read' && !s.peek) return;
    const action = s.view === 'sharing' ? s.back :
      s.view === 'read' && s.peek ? 'unpeek' :
      s.view === 'ask' && s.dock ? 'backToAsk' : escapeActions[s.view] || 'dismiss';
    event.preventDefault();
    runAction(action);
  } else if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k' && free) {
    event.preventDefault();
    runAction('quick');
  } else if (s.view === 'quick' && event.target.id === 'find' && event.key === 'Enter') {
    event.preventDefault();
    const first = document.querySelector('.result');
    if (first?.dataset.do !== 'prepare' || event.target.value.trimStart().startsWith('?')) first?.click();
  } else if (s.view === 'quick' && ['ArrowDown', 'ArrowUp'].includes(event.key)) {
    event.preventDefault();
    const rows = [$('find'), ...document.querySelectorAll('.result')];
    const next = rows.indexOf(event.target) + (event.key === 'ArrowDown' ? 1 : -1);
    rows[(next + rows.length) % rows.length].focus();
  }
});

const initial = location.hash.slice(1);
scene([...scenes.map(([id]) => id), 'start', 'manual', 'changed', 'offline', 'missing'].includes(initial) ? initial : 'ask');

// This is a design annotation outside the app, separate from the reader’s controls.
function steps(active) {
  if (s.view === 'offline') return [
    ['Neon Ink', 'Cancel outstanding work and refuse further requests from this conversation.'],
    ['You', 'Keep searching or dictating on this Mac. Starting another conversation asks again.'],
  ];
  if (s.view === 'local' || (s.view === 'applied' && s.doc === 'journal')) return [
    ['On this Mac', 'Transcribe the recording. Insert the words at the cursor as one change you can undo.'],
    ['Assistant', 'No request. The recording, transcript and note stay on this Mac.'],
  ];
  if (s.view === 'read') return [
    ['Reader', 'Open the note on this Mac. Following a source or returning to your draft sends nothing.'],
    ['You', 'Use ⌘K to start a request when you need one.'],
  ];
  if (s.view === 'quick' || s.view === 'sharing' || (s.view === 'ask' && s.access === 'none')) return [
    ['On this Mac', 'Match note names, actions and saved commands as you type.'],
    ['You', 'Choose the passages yourself or let this conversation search one eligible library.'],
    ['Neon Ink', 'Check the account, model and library before sending any text. Keep other connected tools off.'],
  ];
  if (s.view === 'passages' || (s.access === 'passages' && s.view !== 'voice')) return [
    ['On this Mac', 'Find passages and show the exact text before each request.'],
    ['Assistant', 'Use only the question and checked passages. No library tools or previous conversation are attached.'],
    ['Neon Ink', 'Match returned citations to the passages you shared. Ask before switching to a library search.'],
  ];
  return {
    ask: [
      ['You', 'Allow this conversation to search Iceland. You can stop sharing from the library name.'],
      ['Codex', 'Ask Neon Ink to search, then request the relevant sections. The app checks access on every call.'],
      ['Neon Ink', 'Make links only for passages actually read. End access when the conversation ends.'],
    ],
    inspector: [
      ['You', 'Open a citation and read it alongside the answer.'],
      ['Neon Ink', 'Check that the saved passage still matches. Jump to it locally and remember where you started.'],
      ['Assistant', 'Keep the same conversation. Opening a source gives no extra access.'],
    ],
    voice: [
      ['On this Mac', 'Turn speech into editable words. Keep the recording local.'],
      ['You', 'Send a follow-up to the current conversation or start from the editor with a separate choice of access.'],
      ['Assistant', 'Use the transcript to request a source and a photo. The editor still controls the change.'],
    ],
    photo: [
      ['Assistant', 'Ask for photos related to the chosen frame.'],
      ['On this Mac', 'Check the library and resolve the matches to local thumbnails. Keep filenames, paths and pixels out of the reply.'],
      ['You', 'Pick a version or leave it out. The app adds the local link to the preview.'],
    ],
    review: [
      ['Assistant', 'Suggest text and references to the sources. The assistant has no write tool.'],
      ['Neon Ink', 'Build Markdown locally and check the note, attachment and destination again before saving.'],
      ['You', 'Apply one change or cancel it. If a newer edit arrived, check it before continuing.'],
    ],
    reuse: [
      ['You', 'Save a named set of steps and a destination on this Mac.'],
      ['Neon Ink', 'Leave out the conversation, account access, selected words and previous photo.'],
      ['Next run', 'Use a fresh selection, check access again and finish with a new preview.'],
    ],
  }[active];
}
