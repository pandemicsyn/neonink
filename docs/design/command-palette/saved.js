'use strict';
(() => {
  // The eight examples and their fictional notes

  Object.assign(paths, {
    leaf: 'M20 3C12 7 4 4 4 13a7 7 0 0 0 12 5c4-4 4-10 4-15ZM3 21l10-10',
    keyboard:
      'M3 5h18a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1M5 9h.1M8.5 9h.1M12 9h.1M15.5 9h.1M19 9h.1M5 12h.1M8.5 12h.1M12 12h.1M15.5 12h.1M19 12h.1M8 15h8',
    calendar: 'M5 5h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V7q0-2 2-2M7 3v4m10-4v4M3 10h18M8 14h2m4 0h2M8 17h2',
    share: 'M7 8H5q-2 0-2 2v9q0 2 2 2h14q2 0 2-2v-9q0-2-2-2h-2M12 15V2m-5 5 5-5 5 5',
    pane2: 'M4 4h16q1 0 1 1v14q0 1-1 1H4q-1 0-1-1V5q0-1 1-1M9 4v16',
    docplus: 'M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9zM14 3v6h6M9 14h6m-3-3v6',
    copy: 'M9 9h11v12H9zM5 15H3V3h12v2',
    code: 'M7 6l-6 6 6 6m10-12 6 6-6 6M14 3l-4 18',
    glass: 'M6 3h12M6 21h12M7 3v3c0 3 3 4 5 6-2 2-5 3-5 6v3M17 3v3c0 3-3 4-5 6 2 2 5 3 5 6v3',
    bug: 'M6 14a6 6 0 0 0 12 0V9H6v5M8 9a4 4 0 0 1 8 0M7 3l2 3m8-3-2 3M2 13h4m12 0h4M3 6l3 4m15-4-3 4M3 20l4-4m14 4-4-4M12 13v7',
    checkCircle: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0M7.8 12.2l2.6 2.8 6-6',
    computer: 'M3 18l1.4-2V5.5q0-1 1-1h13q1 0 1 1V16l1.6 2H3ZM4.5 16h15m-17 3.5h19',
    hot: 'M8 8V5a3 3 0 1 0-3 3h14a3 3 0 1 0-3-3v14a3 3 0 1 0 3-3H5a3 3 0 1 0 3 3V8Z',
    expand: 'm8 9 4-4 4 4m-8 6 4 4 4-4',
    trash: 'M4 6h16m-14 0 1 15h10l1-15m-9 0V3h6v3m-5 4v7m4-7v7',
    bot: 'M3 7h18v13H3zM12 7V3m-2 0h4M7.5 12v2m9-2v2M1 11v5m22-5v5',
    back: 'M20 16v-2a5 5 0 0 0-5-5H3m6-6L3 9l6 6',
    pin2: 'M9 3h6l-1 6 4 4v2H6v-2l4-4-1-6m3 12v6',
    moon: 'M21 13a9 9 0 1 1-10-10 7.7 7.7 0 0 0 10 10Z',
    sun: 'M17 12a5 5 0 1 1-10 0 5 5 0 1 1 10 0M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5M17.5 17.5 19 19M5 19l1.5-1.5M17.5 6.5 19 5',
  });
  const examples = {
    clip: {
      tab: 'Research',
      icon: 'quote',
      name: 'Clip to research',
      input: 'selection',
      format: 'quote',
      extras: ['source'],
      dest: 'research',
      key: 'Q',
      tag: 'research',
      head: 'Keep the source with the quote.',
      reason:
        'Every time you read something useful, the passage changes. The destination and citation style stay the same. This is the one I’d try first.',
      test: 'Add a tag, then choose Save & try. Press Return to run it on another note. Does the right source come along?',
      samples: [
        {
          file: 'Aurora',
          section: 'Blue hour',
          text: 'By midnight, a ribbon of green light curved over the ridge. We switched off our headlamps.',
          short: 'The aurora crossed the ridge at midnight.',
        },
        {
          file: 'Shoot plan',
          section: 'South shore',
          text: 'From the south shore, the two peaks frame a low pass. At midnight the aurora crossed that gap.',
          short: 'Two peaks frame the aurora from the south shore.',
        },
      ],
    },
    tasks: {
      tab: 'Tomorrow',
      icon: 'calendar',
      name: 'Pick up tomorrow',
      input: 'note',
      format: 'tasks',
      extras: ['source'],
      dest: 'tomorrow',
      key: 'T',
      tag: 'next',
      head: 'Leave a trail back to unfinished work.',
      reason:
        'At the end of the day, collect just the open tasks from a project note. Tomorrow’s list links back to the original checkboxes, so there’s still only one place to mark each task done.',
      test: 'Compare Input and Result. Finished items disappear. Run it again on the next project.',
      samples: [
        {
          file: 'Iceland prints',
          section: 'Print run',
          text: '- [x] Choose a cover photo\n- [ ] Check the paper stock\n- [ ] Send Liv the final crop\n- [x] Book the print slot',
          short: 'The cover and print slot are set, with paper stock and the final crop still to check.',
        },
        {
          file: 'Launch plan',
          section: 'Before launch',
          text: '- [ ] Update the download link\n- [x] Record the walkthrough\n- [ ] Check the light theme\n- [ ] Ask Sam to test the installer',
          short: 'The walkthrough is ready, with three checks left for launch.',
        },
      ],
    },
    review: {
      tab: 'Review',
      icon: 'ask',
      name: 'Challenge this plan',
      input: 'selection',
      format: 'review',
      extras: ['source'],
      dest: 'private',
      key: 'R',
      tag: 'review',
      head: 'Ask the same hard questions every time.',
      reason:
        'When an agent revises a plan, you might always check for a rollback path and a way to detect failure. Save that review brief. The questions stay in a private draft until you choose to share them.',
      test: 'Open the format step and change the review focus. Check what the model would see before running it.',
      samples: [
        {
          file: 'Search migration',
          section: 'Rollout',
          text: 'On Friday, switch every library to the new index. Delete the old index as soon as the first search succeeds.',
          short: 'Switch all libraries on Friday and retire the old index after one search.',
          review: [
            'What would trigger a rollback?',
            'How would we restore the old index after it’s deleted?',
          ],
          owner: ['Who decides whether to keep the new index?', 'Who handles failures over the weekend?'],
        },
        {
          file: 'Upload changes',
          section: 'Release plan',
          text: 'Enable uploads for everyone at noon. Stop accepting the old format when traffic levels off.',
          short: 'Enable uploads at noon and retire the old format once traffic settles.',
          review: [
            'Which error rate would stop the rollout?',
            'Can we still read new uploads after rolling back?',
          ],
          owner: ['Who watches uploads at noon?', 'Who makes the call to retire the old format?'],
        },
      ],
    },
    bug: {
      tab: 'Bugs',
      icon: 'bug',
      name: 'Draft a bug report',
      input: 'voice',
      format: 'bug',
      extras: [],
      dest: 'copy',
      key: 'B',
      tag: 'bug',
      head: 'Capture the glitch while you can see it.',
      reason:
        'Speak naturally while testing. Get the same report format each time. Copy the draft into your issue tracker after checking it. Nothing gets filed automatically.',
      test: 'Try the second report. The draft makes missing details visible instead of guessing them.',
      samples: [
        {
          file: 'Test log',
          section: 'Small windows',
          text: 'On the small laptop, I open the inspector, then make the window narrower. The two buttons touch. There should still be a gap.',
          short: 'Toolbar buttons touch when the inspector is open.',
          steps: ['Open the inspector.', 'Narrow the window on a small laptop.'],
          actual: 'Two toolbar buttons touch.',
          expected: 'A gap stays visible between them.',
        },
        {
          file: 'Test log',
          section: 'Keyboard',
          text: 'I searched for a document, hit Escape, and then I couldn’t type in the editor.',
          short: 'Typing stops after closing search.',
          steps: ['Search for a document.', 'Press Escape and type in the editor.'],
          actual: 'The editor stops accepting text.',
          expected: 'Not specified.',
        },
      ],
    },
    weekly: {
      tab: 'Weekly',
      icon: 'send',
      name: 'Draft Friday’s update',
      input: 'selection',
      format: 'weekly',
      extras: [],
      dest: 'copy',
      key: 'F',
      tag: 'weekly',
      head: 'Turn project notes into a short update.',
      reason:
        'What shipped? What’s blocked? What’s next? Those questions stay the same each week. Keep that structure and choose exactly which lines to include.',
      test: 'Change the destination to a new note if you want a record. Copy only prepares a draft in this demo.',
      samples: [
        {
          file: 'Studio log',
          section: 'This week',
          text: 'The new gallery is live. We’re waiting for Liv to approve the paper. Send the first proofs next week.',
          short: 'The gallery is live, with proofs waiting on paper approval.',
          week: [
            'The new gallery is live.',
            'Waiting for Liv to approve the paper.',
            'Send the first proofs next week.',
          ],
        },
        {
          file: 'Release log',
          section: 'This week',
          text: 'We shipped dictation. The upload test needs a second account. Next week we’ll try the new installer.',
          short: 'Dictation shipped, and the upload test needs a second account.',
          week: ['Dictation is out.', 'The upload test needs a second account.', 'Try the new installer.'],
        },
      ],
    },
    meeting: {
      tab: 'Meeting',
      icon: 'sound',
      name: 'Wrap up a meeting',
      input: 'voice',
      format: 'meeting',
      extras: [],
      dest: 'append',
      key: 'M',
      tag: 'recap',
      head: 'Say what happened, then check the commitments.',
      reason:
        'Dictate a short recap or select a few lines from your notes. The command keeps the headings and destination. Each run gets new words, and only explicit commitments become tasks.',
      test: 'Switch from Voice memo to Selected text. The rest of the command still works.',
      samples: [
        {
          file: 'Print meeting',
          section: 'Takeaways',
          text: 'We picked the lake photo. Liv will send the print Friday. We should probably ask about framing.',
          short: 'Liv will send the chosen lake print on Friday.',
          decision: 'Use the lake photo.',
          action: 'Liv to send the print Friday.',
        },
        {
          file: 'Launch meeting',
          section: 'Takeaways',
          text: 'We agreed to launch on Tuesday. Sam will check the download link on Monday. A launch video might be nice.',
          short: 'Sam will check the link on Monday before Tuesday’s launch.',
          decision: 'Launch on Tuesday.',
          action: 'Sam to check the download link Monday.',
        },
      ],
    },
    follow: {
      tab: 'Follow-up',
      icon: 'change',
      name: 'Check my feedback',
      input: 'feedback',
      format: 'check',
      dest: 'private',
      extras: ['source'],
      key: 'C',
      tag: 'review',
      head: 'Did the revision answer my question?',
      reason:
        'When an agent revises a plan, compare the part you commented on with the new wording. See the evidence and anything still missing. You decide whether to reply, resolve the thread or approve the change.',
      test: 'Open Input to compare both versions. Try Sample 2, then open the first step and choose Only the changes to see a local comparison without sharing your comment.',
      samples: [
        {
          file: 'Migration plan',
          section: 'Rollback',
          comment: 'Can we roll back? Who makes the call?',
          before: 'Delete the old index after the first successful search.',
          text: 'Keep the old index for 24 hours. Switch back if searches fail.',
          found: 'The plan keeps the old index for 24 hours and says when to switch back.',
          missing: 'Who decides when to switch back?',
        },
        {
          file: 'Pilot plan',
          section: 'Access',
          comment: 'Who can join and when does the trial end?',
          before: 'Start a trial with the team.',
          text: 'Invite just the three volunteer editors. Review their feedback next Friday.',
          found: 'The revised plan limits the pilot to three volunteer editors.',
          missing: 'Is Friday the end of the trial, or just the feedback meeting?',
        },
      ],
    },
    reading: {
      tab: 'Reading',
      icon: 'books',
      name: 'Settle in to read',
      input: 'note',
      format: 'reading',
      dest: 'reading',
      extras: [],
      key: 'L',
      head: 'One shortcut to settle in. One to get back.',
      reason:
        'Maybe you like a larger serif face, a warmer page and the sidebar tucked away when you read. Those choices belong together. When you finish, the same command restores your workspace.',
      test: 'Compare Usual view with Reading. Then save, run it on the second note and press Escape. Your earlier settings come back with the same note open.',
      samples: [
        {
          file: 'Winter journal',
          section: 'The last ferry',
          text: 'We caught the last ferry out of the harbour. By the time we cleared the headland, the water was still enough to hold the lights from both shores.',
          rest: 'Liv put the camera down. For a while we watched the wake smooth itself out behind us.',
        },
        {
          file: 'Field notes',
          section: 'After midnight',
          text: 'The lake froze from the edges in. At midnight, only a narrow strip of open water ran along the centre, dark as ink.',
          rest: 'It was there we saw the first thread of green. A moment later the whole sky began to move.',
        },
      ],
    },
  };
  paths.send = 'M21 3 3 10l8 3 3 8 7-18M11 13 21 3';
  const sources = {
    feedback: ['Comment and changes', 'ask'],
    changes: ['Only the changes', 'change'],
    selection: ['Selected text', 'quote'],
    voice: ['Voice memo', 'mic'],
    note: ['Current note', 'paper'],
  };
  const shapes = {
    reading: ['Reading setup', 'books'],
    check: ['Check for an answer', 'ask'],
    compare: ['Compare versions', 'change'],
    quote: ['Block quote', 'quote'],
    tasks: ['Only open tasks', 'list'],
    review: ['Review questions', 'ask'],
    bug: ['Steps to reproduce', 'bug'],
    weekly: ['Shipped, blocked, next', 'list'],
    meeting: ['Decisions and tasks', 'list'],
    plain: ['Keep the words', 'short'],
    summary: ['One-sentence recap', 'pen'],
  };
  const sinks = {
    research: ['Research.md', 'paper', 'Append to'],
    tomorrow: ['Tomorrow.md', 'calendar', 'Append to'],
    append: ['Current note', 'paper', 'Append to'],
    private: ['Private draft', 'lock', 'Keep as'],
    copy: ['Clipboard', 'copy', 'Copy to'],
    new: ['New note', 'docplus', 'Save as'],
    ask: ['Ask each time', 'folder', 'Destination'],
  };
  const tweaks = {
    source: ['Link to source', 'link'],
    date: ['Add today’s date', 'calendar'],
    tag: ['Add a tag', 'heading'],
  };

  // Command steps and local previews
  const btn = (id, html, cl = '', title = '', extra = '') =>
    `<button type="button" data-cmd="${esc(id)}" class="${cl}" ${title ? 'title="' + esc(title) + '" aria-label="' + esc(title) + '"' : ''} ${extra}>${html}</button>`;
  const icon = (id, sym, title, cl = '') => btn(id, ic(sym), 'icon ' + cl, title);
  const pad = '<span class="spacer"></span>';
  const K = (s) => key(esc(s)),
    paletteKey = () => K('⌘K');
  const order = Object.keys(examples),
    drafts = {},
    saved = {},
    records = [];
  const init = (id) => {
    const x = examples[id];
    return {
      name: x.name,
      input: x.input,
      format: x.format,
      extras: [...x.extras],
      dest: x.dest,
      key: '',
      focus: 'risks',
      tag: x.tag,
      ...(id === 'reading' ? readingDefaults : {}),
    };
  };
  let scene = 'clip',
    mode = 'edit',
    pane = 'result',
    sample = 0,
    menu = '',
    err = '',
    query = '',
    index = 0,
    recording = false,
    runDest = '',
    savedMessage = '';
  const ex = () => examples[scene],
    config = () => (mode === 'edit' ? drafts[scene] : saved[scene]),
    source = () => ex().samples[sample];
  const target = () => runDest || config().dest;
  const data = () => {
    const a = source();
    return {
      ...a,
      where: a.file + '.md',
      loc: a.file + ' › ' + a.section,
      voice: config().input === 'voice',
    };
  };
  const hotkey = (c) => (c.key ? '⌃⇧' + c.key : ''),
    isAsk = () => config().dest === 'ask';
  const isAgent = () => ['summary', 'meeting', 'bug', 'weekly', 'review', 'check'].includes(config().format);
  const isLocal = () => !isAgent();
  function choose(id) {
    scene = id;
    drafts[id] ??= structuredClone(saved[id] || init(id));
    mode = 'edit';
    sample = 0;
    runDest = '';
    change('edit');
  }
  let readingInPalette = false;
  function change(n) {
    if (n !== 'palette') readingInPalette = false;
    mode = n;
    menu = '';
    recording = false;
    err = '';
    pane = 'result';
    render();
    if (mode !== 'edit') say(document.querySelector('#top .title').textContent);
  }
  function clearDemo() {
    for (let k of order) {
      delete drafts[k];
      delete saved[k];
    }
    records.length = 0;
    choose(scene);
    say('Sample commands reset.');
  }
  function say(txt) {
    $('sr').textContent = txt;
  }
  function top() {
    const titles = {
      reading: config().name,
      restored: 'Back to your notes',
      edit: saved[scene] ? 'Edit command' : 'Save as command',
      palette: 'Quick Open',
      confirm: 'Check what’s shared',
      preview: 'Review result',
      done: 'Command complete',
      pick: 'Choose a destination',
    };
    const tips = {
      reading: 'Press Escape to bring back your previous setup.',
      restored: 'Same note, with your earlier type, theme and sidebar.',
      edit: 'Click a step to change it. Try both samples before saving.',
      palette: 'Type a name and press Return. Escape takes you back.',
      confirm: 'Check which words the agent would see.',
      preview: 'Open Markdown to inspect the exact text.',
      done: 'Run again to try the same steps on fresh input.',
      pick: 'The choice applies to this run only.',
    };
    const light = $('window').classList.contains('light');
    $('examples').innerHTML = order
      .map((id) =>
        btn(
          'case:' + id,
          ic(examples[id].icon) + examples[id].tab,
          '',
          '',
          'aria-pressed="' + (id === scene) + '"',
        ),
      )
      .join('');
    $('top').innerHTML =
      `<div class="lights" aria-hidden="true"><i></i><i></i><i></i></div><div class="title" tabindex="-1" role="heading" aria-level="2">${esc(titles[mode])}</div><div class="tools">${Object.keys(saved).length && !['palette', 'reading'].includes(mode) ? btn('palette', paletteKey(), 'cmdK', 'Open saved commands') : ''}${icon('theme', light ? 'moon' : 'sun', light ? 'Try dark mode' : 'Try light mode')}</div>`;
    $('under').innerHTML =
      `<span>${tips[mode]}</span>${pad}${btn('reset', ic('redo') + ' Reset demo', 'subtle')}`;
    $('take').innerHTML =
      `<h2>${esc(ex().head)}</h2><div><p>${esc(ex().reason)}</p><p>${esc(ex().test)}</p></div>`;
    $('fine').textContent =
      'Interactive study with sample notes, transcripts and replies. Nothing leaves this page. Reloading clears your changes.';
  }
  const whatsShared = () =>
    ({
      feedback: 'one shared comment and both excerpts',
      changes: 'both excerpts',
      note: 'the sample note',
      selection: 'the selected text',
      voice: 'the transcript',
    })[config().input];
  const compatible = () =>
    scene === 'follow'
      ? config().input === 'feedback'
        ? ['check', 'compare']
        : ['compare']
      : [...new Set([ex().format, 'plain', 'quote', 'summary'])].filter(
          (k) => !(k === 'tasks' && data().voice),
        );
  const destinations = () => [
    ...new Set([ex().dest, 'research', 'tomorrow', 'append', 'new', 'private', 'copy', 'ask']),
  ];
  function plan() {
    return (
      {
        check:
          'Compare the shared comment with both excerpts. Point to the new wording and draft a question about anything still missing. Leave the thread open.',
        review:
          config().focus === 'risks'
            ? 'Ask two questions about early signs of failure and how to roll back the change.'
            : 'Ask two questions about who makes the decision and who handles follow-up.',
        bug: 'List the steps, what happened and what was expected. Flag any missing details.',
        meeting:
          'List decisions and confirmed tasks. Include names and deadlines only when someone mentions them.',
        weekly: 'Write a brief update with three headings. What shipped? What’s blocked? What’s next?',
        summary: 'Sum this up in one sentence. Stick to the facts in the text.',
      }[config().format] || ''
    );
  }
  function newNoteName() {
    if (mode === 'done') return records.at(-1).route;
    const base =
      config()
        .name.trim()
        .replace(/[\\/:]/g, '-') || 'Untitled';
    const existing = new Set(
      [...records.map((r) => r.route.split(' / ').at(-1)), data().where, 'Research.md', 'Tomorrow.md'].map(
        (s) => s.toLowerCase(),
      ),
    );
    let name = base + '.md';
    for (let n = 2; existing.has(name.toLowerCase()); n++) name = base + ' ' + n + '.md';
    return name;
  }
  function route() {
    return {
      research: 'Iceland / Research.md',
      tomorrow: 'Daily / Tomorrow.md',
      append: data().where + ' · End of note',
      new: newNoteName(),
      private: 'Private draft',
      copy: 'Clipboard',
      ask: 'Choose at run time',
    }[target()];
  }
  function inputText() {
    const a = data(),
      c = config();
    if (scene === 'follow')
      return (
        (c.input === 'feedback' ? 'My comment\n' + a.comment + '\n\n' : '') +
        'Earlier\n' +
        a.before +
        '\n\nRevised\n' +
        a.text
      );
    if (c.input === 'note') return '## ' + a.section + '\n\n' + a.text;
    if (c.input === 'selection' && scene === 'tasks') return a.text.split('\n').slice(0, 2).join('\n');
    return a.text;
  }
  function openTasks() {
    return inputText()
      .split('\n')
      .filter((l) => l.startsWith('- [ ] '))
      .map((l) => l.slice(6));
  }
  function output() {
    const a = data(),
      c = config(),
      txt = inputText(),
      lines = [];
    switch (c.format) {
      case 'check':
        lines.push('## What changed\n' + a.found + '\n\n## Still worth asking\n' + a.missing);
        break;
      case 'compare':
        lines.push('## Earlier\n' + a.before + '\n\n## Revised\n' + a.text);
        break;
      case 'quote':
        lines.push(
          txt
            .split('\n')
            .map((l) => '> ' + l)
            .join('\n'),
        );
        break;
      case 'tasks':
        lines.push(
          openTasks()
            .map((t) => '- ' + t)
            .join('\n'),
        );
        break;
      case 'review':
        lines.push(
          '## ' +
            (c.focus === 'risks' ? 'Rollback questions' : 'Ownership questions') +
            '\n' +
            a[c.focus === 'risks' ? 'review' : 'owner'].map((t) => '- ' + t).join('\n'),
        );
        break;
      case 'bug':
        lines.push(
          '## Steps to reproduce\n' +
            a.steps.map((t, i) => i + 1 + '. ' + t).join('\n') +
            '\n\n**Actual**  ' +
            a.actual +
            '\n\n**Expected**  ' +
            a.expected,
        );
        break;
      case 'meeting':
        lines.push('## Decisions\n- ' + a.decision + '\n\n## Action items\n- [ ] ' + a.action);
        break;
      case 'weekly':
        lines.push(a.week.map((t, i) => '**' + ['Shipped', 'Blocked', 'Next'][i] + '**  ' + t).join('\n\n'));
        break;
      case 'summary':
        lines.push(
          scene === 'tasks' && c.input === 'selection'
            ? ['The cover is set, and the paper stock needs checking.', 'The download link needs updating.'][
                sample
              ]
            : a.short,
        );
        break;
      default:
        lines.push(txt);
    }
    for (const k of c.extras) {
      if (k === 'source') lines.push('[[' + a.file + '#' + a.section + ']]');
      if (k === 'tag' && c.tag) lines.push('#' + c.tag);
      if (k === 'date')
        lines.push(
          new Date().toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' }),
        );
    }
    return lines.join('\n\n');
  }
  function rendered() {
    return output()
      .split('\n\n')
      .map((p) => {
        if (p.startsWith('> ')) return '<blockquote>' + esc(p.replace(/^> /gm, '')) + '</blockquote>';
        if (p.startsWith('[['))
          return btn('source', ic('link') + esc(data().loc), 'sourceLink', 'Show source in this sample');
        if (p.startsWith('#') && !p.startsWith('##')) return '<span class="tag">' + esc(p) + '</span>';
        return (
          '<div class="para">' +
          p
            .split('\n')
            .map((l) => {
              if (l.startsWith('## ')) return '<h4>' + esc(l.slice(3)) + '</h4>';
              if (l.startsWith('- [ ] ') || l.startsWith('- [x] '))
                return `<div class="item">${ic(l[3] === 'x' ? 'checkCircle' : 'square')}<span>${esc(l.slice(6))}</span></div>`;
              if (l.startsWith('- '))
                return `<div class="item"><span class="dot">•</span><span>${esc(l.slice(2))}</span></div>`;
              return '<div>' + esc(l).replace(/^\*\*([^*]+)\*\*/, '<b>$1</b>') + '</div>';
            })
            .join('') +
          '</div>'
        );
      })
      .join('');
  }
  function inputCard() {
    const a = data(),
      sel = config().input === 'selection';
    if (scene === 'follow')
      return `<div class="inputCard"><div class="file">${ic('paper')}${esc(a.loc)}</div>
 ${config().input === 'feedback' ? '<div class="compareText"><h4>My shared comment</h4><mark>' + esc(a.comment) + '</mark></div>' : ''}
 <div class="compareText"><h4>Earlier</h4>${esc(a.before)}</div>
 <div class="compareText"><h4>Revised</h4>${esc(a.text)}</div></div>`;
    const bars = [
      3, 7, 15, 18, 8, 5, 12, 22, 31, 17, 9, 5, 15, 7, 4, 17, 24, 36, 28, 12, 5, 9, 6, 3, 6, 18, 25, 16, 10,
      6, 4, 8, 12, 15, 6, 8, 5, 19, 26, 20, 12, 8, 17, 10, 6, 4, 6, 8, 4, 2,
    ]
      .map((n) => '<i style="height:' + n + 'px"></i>')
      .join('');
    return `<div class="inputCard"><div class="file">${ic(a.voice ? 'mic' : 'paper')} ${a.voice ? 'Voice memo · Sample transcript' : esc(a.where)}</div>
 ${a.voice ? '<div class="wave" aria-hidden="true">' + bars + '</div>' : sel ? '<h3>' + esc(a.section) + '</h3>' : ''}
 <div class="rawInput">${sel ? '<mark>' + esc(inputText()) + '</mark>' : esc(inputText())}</div></div>`;
  }
  function preview() {
    if (isReading()) return readingPreview();
    const c = config(),
      image = scene === 'clip' && target() === 'research';
    const controls = ['result', 'input', 'md']
      .map((id, i) =>
        btn(
          'view:' + id,
          ['Result', 'Input', 'Markdown'][i],
          'seg',
          '',
          'aria-pressed="' + (id === pane) + '"',
        ),
      )
      .join('');
    const sampleBtn =
      mode === 'edit'
        ? btn('example', ic('change') + 'Sample ' + (sample + 1), 'swap', 'Switch to sample ' + (2 - sample))
        : '';
    const line = `<div class="file">${ic(sinks[target()][1])} ${esc(route())}</div>`;
    const past =
      mode === 'done' && ['research', 'tomorrow', 'append'].includes(target())
        ? records.slice(0, -1).filter((r) => r.route === route())
        : [];
    const history = past.length
      ? `<details class="earlier"><summary>${past.length === 1 ? 'One earlier addition' : past.length + ' earlier additions'} in this note</summary>${past.map((r) => '<pre>' + esc(r.text) + '</pre>').join('')}</details>`
      : '';
    const article =
      pane === 'input'
        ? inputCard()
        : pane === 'md'
          ? line + '<pre>' + esc(output()) + '</pre>'
          : `${line}
 ${image ? '<h3>Light studies</h3><div class="landscape" role="img" aria-label="Aurora over the Icelandic mountains"></div>' : ''}
 ${c.format === 'tasks' && target() === 'tomorrow' ? '<h3>Pick up tomorrow</h3>' : ''}
 <div class="output">${rendered()}</div>${history}`;
    return `<div class="viewbar"><div class="segmented" aria-label="Preview">${controls}</div>${pad}${sampleBtn}</div><article class="page">${article}</article>`;
  }
  function footer(left, buttons) {
    return `<div class="bottom"><div class="privacy">${left}</div>${pad}<div class="ctas">${buttons}</div></div>`;
  }
  function option(cmd, sym, name, desc, active) {
    return btn(
      cmd,
      ic(sym) +
        '<span><b>' +
        esc(name) +
        '</b>' +
        (desc ? '<small>' + esc(desc) + '</small>' : '') +
        '</span>' +
        pad +
        (active ? ic('check', 'tick') : ''),
      'option' + (active ? ' chosen' : ''),
    );
  }
  function choiceMenu() {
    if (!menu) return '';
    if (isReading()) return readingMenu();
    const c = config(),
      t = { input: 'Start with', format: 'Format', dest: 'Destination', extra: 'Add a step' };
    const sets = { input: sources, format: shapes, dest: sinks, extra: tweaks },
      set = sets[menu];
    let ids = menu === 'dest' ? destinations() : menu === 'format' ? compatible() : Object.keys(set);
    if (menu === 'input') ids = scene === 'follow' ? ['feedback', 'changes'] : ['selection', 'note', 'voice'];
    if (menu === 'input' && ['tasks', 'clip', 'review'].includes(scene))
      ids = ids.filter((k) => k !== 'voice');
    if (menu === 'extra') ids = ids.filter((k) => !c.extras.includes(k));
    const detail = {
      feedback: 'Check one shared comment against the revision',
      changes: 'Compare excerpts on this Mac',
      selection: 'Use just the highlighted passage',
      note: 'Use the whole open note',
      voice: 'Use a fresh transcript',
      source: 'Add a link back to the original section',
      tag: 'Use the same tag each time',
      date: 'Use the day you run the command',
    };
    const choices = ids
      .map((k) =>
        option(
          'set:' + k,
          set[k][1],
          set[k][0],
          menu === 'format'
            ? ['plain', 'quote', 'tasks', 'compare'].includes(k)
              ? 'On this Mac'
              : 'With Codex'
            : menu === 'dest'
              ? {
                  research: 'Append to the research note',
                  tomorrow: 'Add to the next day’s note',
                  append: 'Add at the end',
                  private: 'Keep it just for you',
                  copy: 'Review before copying',
                  new: 'Leave the original as it is',
                  ask: 'Choose when you run it',
                }[k]
              : detail[k],
          c[menu] === k,
        ),
      )
      .join('');
    const focus =
      menu === 'format' && c.format === 'review'
        ? `<h4>Review focus</h4>${option('focus:risks', 'back', 'Rollback', 'How would we recover?', c.focus === 'risks')}${option('focus:people', 'ask', 'Ownership', 'Who makes the call?', c.focus === 'people')}`
        : '';
    return `<div class="veil" data-cmd="close"><section class="pop" role="dialog" aria-modal="true" aria-label="${t[menu]}"><div class="popTitle">${t[menu]}${pad}${icon('close', 'close', 'Close')}</div>${choices}${focus}</section></div>`;
  }
  function step(k, desc) {
    const c = config(),
      set = { input: sources, format: shapes, dest: sinks }[k][c[k]];
    const title =
      k === 'format' && c.format === 'review'
        ? c.focus === 'risks'
          ? 'Rollback questions'
          : 'Ownership questions'
        : set[0];
    return `<div class="step ${k}">${btn('menu:' + k, `<span class="stepIcon">${ic(set[1])}</span><span class="stepLabel"><small>${esc(desc)}</small><strong>${esc(title)}</strong></span>${pad}${ic('expand', 'chev')}`, 'stepBtn')}</div>`;
  }
  function extra(k) {
    const c = config();
    return `<div class="step plus"><span class="stepIcon">${ic(tweaks[k][1])}</span><span class="extraLabel">${k === 'tag' ? '<input id="tag" aria-label="Tag" placeholder="Tag" maxlength="20" value="' + esc(c.tag) + '">' : esc(tweaks[k][0])}</span>${pad}${icon('remove:' + k, 'close', 'Remove ' + tweaks[k][0])}</div>`;
  }
  function editor() {
    const c = config(),
      hot = hotkey(c),
      hasExtra = Object.keys(tweaks).length > c.extras.length;
    const steps = isReading()
      ? readingSteps()
      : step('input', 'Start with') +
        step(
          'format',
          scene === 'follow'
            ? isLocal()
              ? 'On this Mac'
              : 'With Codex'
            : isLocal()
              ? 'Format on this Mac'
              : 'Format with Codex',
        ) +
        c.extras.map(extra).join('') +
        (hasExtra
          ? `<div class="step addStep">${btn('menu:extra', ic('add') + 'Add step', 'addBtn')}</div>`
          : '') +
        step('dest', sinks[c.dest][2]);
    const keyboard =
      btn(
        'record',
        recording ? 'Press a letter…' : hot ? K(hot) : 'Set shortcut',
        'bindingKey' + (recording ? ' recording' : ''),
        recording ? 'Press a letter for Control Shift, or Escape to cancel' : 'Choose a keyboard shortcut',
      ) + (hot && !recording ? icon('unbind', 'close', 'Remove shortcut') : '');
    const hint = isReading()
      ? ic('back') + '<span>Restores your settings when you finish</span>'
      : isLocal()
        ? ic('computer') + '<span>Runs on this Mac</span>'
        : ic('agent') + '<span>Codex would get ' + whatsShared() + '</span>';
    return `<div class="split">
 <section class="builder">
 <div class="namebox"><span class="nameIcon">${ic(ex().icon)}</span><input id="name" aria-label="Command name" placeholder="Name your command" spellcheck="false" maxlength="42" value="${esc(c.name)}">${icon('rename', 'pen', 'Rename command')}</div>
 <div class="chain">${steps}</div>
 <div class="binding">${ic('keyboard')}Shortcut${pad}${keyboard}</div>
 <div id="error" role="alert">${esc(err)}</div>
 </section>
 <div id="right" class="right">${preview()}</div>
 </div>${footer(hint, btn('restore', saved[scene] ? 'Revert' : 'Start over', 'secondary') + btn('save', 'Save &amp; try ' + ic('right'), 'primary'))}${choiceMenu()}`;
  }

  // A temporary reading setup
  const isReading = () => scene === 'reading';
  const readingSettings = {
    look: {
      title: 'Theme',
      icon: 'theme',
      options: { parchment: 'Parchment', midnight: 'Midnight', paper: 'Paper' },
    },
    font: {
      title: 'Typeface',
      icon: 'type',
      options: { serif: 'Serif', sans: 'System', mono: 'Monospaced' },
    },
    size: {
      title: 'Text size',
      icon: 'short',
      options: { 16: '16 pt', 18: '18 pt', 20: '20 pt', 22: '22 pt' },
    },
    sidebar: { title: 'Sidebar', icon: 'pane2', options: { hide: 'Hide while reading', show: 'Keep open' } },
  };
  const readingDefaults = { look: 'parchment', font: 'serif', size: '20', sidebar: 'hide' };
  const normalReading = { look: 'midnight', font: 'sans', size: '16', sidebar: 'show' };
  let previousView = null;
  function readingSteps() {
    const c = config();
    return Object.entries(readingSettings)
      .map(([k, info], i) => {
        const cls = ['input', 'format', 'plusType', 'dest'][i];
        return `<div class="step ${cls}">${btn('menu:' + k, `<span class="stepIcon">${ic(info.icon)}</span><span class="stepLabel"><small>${esc(info.title)}</small><strong>${esc(info.options[c[k]])}</strong></span>${pad}${ic('expand', 'chev')}`, 'stepBtn')}</div>`;
      })
      .join('');
  }
  function readingMenu() {
    const c = config(),
      s = readingSettings[menu];
    const choices = Object.entries(s.options)
      .map(([k, label]) => option('set:' + k, s.icon, label, '', k === c[menu]))
      .join('');
    return `<div class="veil" data-cmd="close"><section class="pop" role="dialog" aria-modal="true" aria-label="${s.title}"><div class="popTitle">${s.title}${pad}${icon('close', 'close', 'Close')}</div>${choices}</section></div>`;
  }
  function book(c) {
    const a = data(),
      scale = c.size / 16;
    return `<article class="book ${c.look} ${c.font}" style="--scale:${scale}">
 ${c.sidebar === 'show' ? `<div class="rail" aria-label="Library sidebar">${ic('books')}${ic('find')}${ic('inbox')}${ic('folder')}</div>` : ''}
 <div class="prose"><div class="file">${ic('paper')}${esc(a.where)}</div><h3>${esc(a.section)}</h3><p>${esc(a.text)}</p><p>${esc(a.rest)}</p></div></article>`;
  }
  function readingPreview() {
    const choices = ['result', 'input']
      .map((k, i) =>
        btn('view:' + k, ['Reading', 'Usual view'][i], 'seg', '', 'aria-pressed="' + (k === pane) + '"'),
      )
      .join('');
    return `<div class="viewbar"><div class="segmented">${choices}</div>${pad}${btn('example', ic('change') + 'Sample ' + (sample + 1), 'swap', 'Switch to sample ' + (2 - sample))}</div>
 <div class="bookFrame">${book(pane === 'result' ? config() : normalReading)}</div>`;
  }
  function readingView() {
    const on = mode === 'reading',
      c = on ? config() : previousView || normalReading;
    const action = on
      ? btn('finish', 'End reading ' + K('Esc'), 'primary')
      : btn('edit', 'Edit command', 'secondary') + btn('again', 'Read again ' + ic('right'), 'primary');
    const sub = on
      ? 'Only this window · ' + readingSettings.look.options[c.look] + ' · ' + c.size + ' pt'
      : 'Usual view restored · ' + readingSettings.look.options[c.look] + ' · ' + c.size + ' pt';
    return `<div class="immersive">${book(c)}</div>${footer(ic(on ? 'books' : 'checkCircle') + '<span>' + sub + '</span>', action)}`;
  }

  // Quick Open, confirmation and keyboard controls

  function commandHits() {
    const q = query.trim().toLowerCase().replace(/^>\s*/, '');
    return Object.keys(saved)
      .filter((id) => saved[id].name.toLowerCase().includes(q))
      .sort((a, b) => Number(b === scene) - Number(a === scene));
  }
  function results() {
    const ids = commandHits();
    index = Math.max(0, Math.min(index, ids.length - 1));
    return (
      ids
        .map((id, j) => {
          const c = saved[id],
            details =
              id === 'reading'
                ? readingSettings.look.options[c.look] +
                  ' · ' +
                  c.size +
                  ' pt · ' +
                  readingSettings.font.options[c.font]
                : sources[c.input][0] + ' → ' + shapes[c.format][0] + ' → ' + sinks[c.dest][0];
          return btn(
            'run:' + id,
            ic(examples[id].icon) +
              '<span><b>' +
              esc(c.name) +
              '</b><small>' +
              esc(details) +
              '</small></span>' +
              pad +
              (c.key ? K(hotkey(c)) : '') +
              (j === index ? K('↩') : ''),
            'option ' + (j === index ? 'chosen' : ''),
            '',
            'id="choice' + j + '" role="option" aria-selected="' + (index === j) + '"',
          );
        })
        .join('') || '<p class="empty">No saved command matches. Try a shorter name.</p>'
    );
  }
  function paletteContext() {
    const id = commandHits()[index];
    if (!id) return '<div class="contextlabel">Try the name you gave your command.</div>';
    const before = scene;
    scene = id;
    const a = data(),
      v = `<div class="contextlabel">${a.voice ? 'New voice memo' : isReading() ? 'Open note' : 'New input'}</div>${isReading() ? '<div class="inputCard"><div class="file">' + ic('paper') + esc(a.where) + '</div><h3>' + esc(a.section) + '</h3><div class="rawInput">' + esc(a.text) + '</div></div>' : inputCard()}`;
    scene = before;
    return v;
  }
  function launcher() {
    return `<div class="tryout">
 <div class="context" id="context">${paletteContext()}</div>
 <div class="floatSheet"><div class="search">${ic('find')}<input type="text" placeholder="Find a saved command" autocomplete="off" spellcheck="false" aria-label="Find a saved command" role="combobox" aria-controls="listbox" aria-expanded="true" id="query" value="${esc(query)}"><span>${paletteKey()}</span></div>
 <p class="mycommands">My commands</p><div id="listbox" role="listbox" aria-label="Saved commands">${results()}</div>
 <div class="palettefoot">${btn('edit', ic('pen') + ' Edit command', 'subtle')}${pad}${btn('run', 'Run ' + K('↩'), 'last')}</div></div></div>
 ${footer(ic('checkCircle') + '<span>' + esc(savedMessage || 'Choose a command saved in this demo.') + '</span>', btn('example', ic('change') + 'Swap sample', 'secondary'))}`;
  }
  function consent() {
    return `<div class="split runView"><div class="sourcePane"><div class="transcript">${inputCard()}</div></div>
 <div class="reviewBox"><div class="model">${ic('agent')} Codex</div><h3>${esc(config().name)}</h3><p class="prompt">${esc(plan())}</p>
 <p>The request would include these instructions and ${whatsShared()}. Nothing else from your library would be included.</p>
 <p>In the app, this would count toward your plan.</p></div></div>
 ${footer(ic('lock') + '<span>Demo only. Nothing is sent.</span>', btn('palette', 'Back', 'secondary') + btn('format', 'Try sample reply', 'primary'))}`;
  }
  function chooseDest() {
    const choice = destinations()
      .filter((k) => k !== 'ask')
      .map((k) => option('place:' + k, sinks[k][1], sinks[k][0], sinks[k][2], false))
      .join('');
    return `<section class="pickList"><h3>Where should this go?</h3>${choice}</section>${footer('Just for this run', btn('palette', 'Back', 'secondary'))}`;
  }
  const actionLabel = () =>
    ({ copy: 'Copy draft', new: 'Create note', private: 'Keep draft' })[target()] || 'Append to note';
  function runPage() {
    const k = target(),
      a = data();
    let intro =
      k === 'copy'
        ? 'Check the text before copying it. You decide where to paste it.'
        : k === 'private'
          ? 'Only you can see this draft. Nothing is posted to the review thread.'
          : k === 'new'
            ? 'The result will go in a new note. Your original stays as it is.'
            : 'Your original stays in place. This adds the result to the end of the note.';
    if (scene === 'follow') {
      if (k === 'append') intro = 'This edits the plan and clears any earlier approval.';
      intro += ' Your review stays open.';
    }
    if (config().format === 'tasks')
      intro =
        'The checkboxes stay in ' +
        a.where +
        '. ' +
        (config().extras.includes('source')
          ? 'Use the link to check off a task in the original note.'
          : 'The new list contains just the task names.');
    return `<div class="split runView"><div class="reviewBox">
 <span class="model">${ic(ex().icon)} ${esc(config().name)}</span>
 <h3>${esc(actionLabel())}?</h3>
 <div class="receiptRow">${ic(sources[config().input][1])}<span>${esc(a.loc)}</span></div>
 <div class="receiptRow">${ic('right')}<span>${esc(route())}</span></div>
 <p>${esc(intro)}</p>
 ${isAsk() ? btn('pick', 'Change destination', 'quietLink') : ''}</div>
 <div class="right" id="right">${preview()}</div></div>
 ${footer(ic(isAgent() ? 'agent' : 'computer') + '<span>' + (isAgent() ? 'Sample response · No request sent' : 'On this Mac · Sample content') + '</span>', btn('palette', 'Back', 'secondary') + btn('apply', actionLabel(), 'primary'))}`;
  }
  function done() {
    const result = records.at(-1);
    if (!result || result.id !== scene) return '';
    const c = config();
    const label =
      { copy: 'Copy preview', private: 'Private draft ready', new: 'Note created' }[target()] ||
      'Added to ' + result.route.split('/').at(-1).trim().replace(' · End of note', '');
    return `<div class="split runView"><div class="reviewBox">
 <span class="complete">${ic('checkCircle')}</span>
 <h3>${esc(label)}</h3><p>${target() === 'copy' ? 'The demo leaves your system clipboard alone.' : 'This change only exists in the sample.'}</p><p>Next time, use ${hotkey(c) ? K(hotkey(c)) + ' or ' : ''}${paletteKey()} and type <b>${esc(c.name)}</b>.</p>
 <div class="receiptRow">${btn('edit', ic('pen') + 'Edit command', 'quietLink')}</div></div>
 <div class="right" id="right">${preview()}</div></div>
 ${footer(ic('checkCircle') + '<span>Saved in this demo</span>', btn('undo', ic('back') + 'Undo', 'secondary') + btn('again', 'Run again ' + ic('right'), 'primary'))}`;
  }
  function render(focus) {
    top();
    const page = {
      reading: readingView,
      restored: readingView,
      edit: editor,
      palette: launcher,
      confirm: consent,
      pick: chooseDest,
      preview: runPage,
      done,
    };
    $('app').innerHTML = page[mode]();
    const el =
      (focus && document.querySelector('[data-cmd="' + focus + '"]')) ||
      document.querySelector('.pop .chosen,.pop .option') ||
      $('query') ||
      (mode === 'edit' ? null : document.querySelector('#top .title'));
    if (el) {
      el.focus({ preventScroll: true });
      if (el.id === 'query') el.setSelectionRange(query.length, query.length);
    }
    if (mode === 'palette') armSearch();
  }
  function armSearch() {
    const i = $('query');
    if (!i) return;
    const ids = commandHits();
    const active = $('choice' + index);
    if (active) i.setAttribute('aria-activedescendant', active.id);
    else i.removeAttribute('aria-activedescendant');
    const runButton = document.querySelector('[data-cmd="run"]');
    runButton.disabled = !ids.length;
    $('context').innerHTML = paletteContext();
    document.querySelector('[data-cmd="edit"]').disabled = !ids.length;
    if (active) {
      const list = $('listbox'),
        r = active.getBoundingClientRect(),
        l = list.getBoundingClientRect();
      if (r.bottom > l.bottom) list.scrollTop += r.bottom - l.bottom;
      else if (r.top < l.top) list.scrollTop -= l.top - r.top;
    }
  }
  function quick(savedNow = false) {
    if (mode === 'reading') readingInPalette = true;
    if (!Object.keys(saved).length) return;
    if (!saved[scene]) {
      scene = Object.keys(saved)[0];
      sample = 0;
    }
    query = '';
    index = 0;
    runDest = '';
    savedMessage = savedNow ? 'Saved. Try it on a fresh sample.' : 'Choose a command to run on this sample.';
    change('palette');
  }
  function save() {
    const c = drafts[scene];
    c.name = c.name.trim();
    if (!c.name || /^[>?#]/.test(c.name)) return problem('Give the command a name that starts with a word.');
    if (
      Object.entries(saved).some(([id, s]) => id !== scene && s.name.toLowerCase() === c.name.toLowerCase())
    )
      return problem('That name is taken. Pick another.');
    if (c.extras.includes('tag') && !c.tag.trim()) return problem('Give the tag a name or remove that step.');
    const conflict = shortcutOwner(c.key);
    if (conflict) return problem('That shortcut belongs to “' + conflict.name + '”.');
    saved[scene] = structuredClone(c);
    sample = 1 - sample;
    quick(true);
    say(c.name + ' saved.');
  }
  function problem(msg) {
    err = msg;
    const el = $('error');
    if (el) el.textContent = msg;
  }
  function run(id) {
    if (!id || !saved[id]) return;
    scene = id;
    runDest = '';
    if (isReading()) {
      if (mode === 'reading' || readingInPalette) return change('restored');
      previousView = { ...normalReading };
      return change('reading');
    }
    change(isAsk() ? 'pick' : isAgent() ? 'confirm' : 'preview');
  }
  function setItem(k) {
    const c = drafts[scene],
      where = menu;
    if (where === 'extra') c.extras.push(k);
    else c[where] = k;
    if (scene === 'follow' && where === 'input') c.format = k === 'changes' ? 'compare' : 'check';
    if (!isReading() && !compatible().includes(c.format)) c.format = 'plain';
    menu = '';
    pane = 'result';
    render('menu:' + where);
  }
  function shortcutOwner(k) {
    return k && Object.entries(saved).find(([id, c]) => id !== scene && c.key === k)?.[1];
  }
  function shortcut(k) {
    const clash = shortcutOwner(k);
    if (clash) {
      recording = false;
      render();
      problem('That shortcut belongs to “' + clash.name + '”.');
      return;
    }
    const c = drafts[scene];
    c.key = k;
    recording = false;
    err = '';
    render('record');
  }
  function handle(cmd) {
    const [op, x] = cmd.split(':');
    const c = config();
    if (recording && op !== 'record') recording = false;
    switch (op) {
      case 'case':
        choose(x);
        document.querySelector('[data-cmd="case:' + x + '"]')?.focus({ preventScroll: true });
        return;
      case 'theme':
        $('window').classList.toggle('light');
        top();
        return;
      case 'rename':
        $('name').focus();
        $('name').select();
        return;
      case 'record':
        recording = !recording;
        err = '';
        render('record');
        return;
      case 'unbind':
        return shortcut('');
      case 'menu':
        menu = x;
        render();
        return;
      case 'close': {
        const previous = menu;
        menu = '';
        render('menu:' + previous);
        return;
      }
      case 'set':
        return setItem(x);
      case 'focus':
        c.focus = x;
        menu = '';
        pane = 'result';
        render('menu:format');
        return;
      case 'remove':
        c.extras = c.extras.filter((y) => y !== x);
        render();
        return;
      case 'view':
      case 'source':
        pane = op === 'source' ? 'input' : x;
        $('right').innerHTML = preview();
        document.querySelector('[data-cmd="view:' + pane + '"]')?.focus({ preventScroll: true });
        return;
      case 'example':
        sample = 1 - sample;
        render(mode === 'edit' ? 'example' : null);
        return;
      case 'save':
        return save();
      case 'restore':
        drafts[scene] = structuredClone(saved[scene] || init(scene));
        return choose(scene);
      case 'palette':
        return quick();
      case 'finish':
        return change('restored');
      case 'edit':
        if (mode === 'palette') scene = commandHits()[index] || scene;
        runDest = '';
        change('edit');
        $('name').focus({ preventScroll: true });
        return;
      case 'run':
        return run(x || commandHits()[index]);
      case 'format':
        return change('preview');
      case 'place':
        runDest = x;
        return change(isAgent() ? 'confirm' : 'preview');
      case 'pick':
        return change('pick');
      case 'apply':
        records.push({ id: scene, route: route(), text: output(), sample });
        change('done');
        say('Applied to sample. Undo is available.');
        return;
      case 'again':
        if (!isReading()) sample = 1 - sample;
        return run(scene);
      case 'undo':
        records.pop();
        change('preview');
        say('Undone.');
        return;
      case 'reset':
        return clearDemo();
    }
  }
  $('study').addEventListener('click', (e) => {
    const el = e.target.closest('[data-cmd]');
    if (!el || el.disabled) return;
    if (el.classList.contains('veil') && el !== e.target) return;
    handle(el.dataset.cmd);
  });
  $('study').addEventListener('input', (e) => {
    const v = e.target.value;
    if (e.target.id === 'query') {
      query = v;
      index = 0;
      $('listbox').innerHTML = results();
      armSearch();
    }
    if (['name', 'tag'].includes(e.target.id)) {
      const name = e.target.id === 'name';
      drafts[scene][e.target.id] = name ? v : v.replace(/[^\p{L}\p{N}_-]/gu, '');
      if (!name) e.target.value = drafts[scene].tag;
      err = '';
      $('error').textContent = '';
      $('right').innerHTML = preview();
    }
  });
  document.addEventListener('keydown', (e) => {
    if (e.isComposing || e.defaultPrevented) return;
    const k = e.key,
      now = String(k).toUpperCase();
    const use = (fn) => {
      e.preventDefault();
      fn();
    };
    if (recording) {
      if (k === 'Escape' || k === 'Tab')
        return use(() => {
          recording = false;
          render('record');
        });
      if (/^[A-Z]$/.test(now)) return use(() => shortcut(now));
      if (k !== 'Shift') e.preventDefault();
      return;
    }
    if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && now === 'K' && Object.keys(saved).length)
      return use(quick.bind(null, false));
    if (e.ctrlKey && e.shiftKey && !e.altKey && !e.metaKey && e.code.startsWith('Key')) {
      const id = Object.keys(saved).find((id) => saved[id].key === e.code.slice(3));
      if (id) return use(() => run(id));
    }
    if (k === 'Escape') {
      if (mode === 'reading') return use(() => handle('finish'));
      if (menu) return use(() => handle('close'));
      if (mode === 'palette' && readingInPalette) return use(() => change('reading'));
      if (mode === 'palette') return use(() => handle('edit'));
      if (mode !== 'edit') return use(() => quick());
    }
    if (menu) {
      const opts = [...document.querySelectorAll('.pop button')],
        i = opts.indexOf(document.activeElement);
      if (['ArrowDown', 'ArrowUp', 'Tab'].includes(k))
        return use(() =>
          opts[(i + (k === 'ArrowUp' || e.shiftKey ? -1 : 1) + opts.length) % opts.length]?.focus(),
        );
    }
    if (e.target.id === 'query') {
      if (k === 'Enter') return use(() => handle('run'));
      const n = commandHits().length;
      if (n && ['ArrowDown', 'ArrowUp'].includes(k))
        return use(() => {
          index = (index + (k === 'ArrowDown' ? 1 : -1) + n) % n;
          $('listbox').innerHTML = results();
          armSearch();
        });
    }
    if (mode === 'edit' && e.target.id === 'name' && k === 'Enter' && !menu) return use(save);
    if (mode === 'edit' && e.metaKey && k === 'Enter' && !menu) return use(save);
    if (mode === 'done' && (e.metaKey || e.ctrlKey) && now === 'Z') return use(() => handle('undo'));
  });
  choose('clip');
})();
