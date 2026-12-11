(() => {
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const esc = s => String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

  // ---------- design state ----------
  const store = {
    get(k, d) { try { return localStorage.getItem('wp.' + k) || d; } catch { return d; } },
    set(k, v) { try { localStorage.setItem('wp.' + k, v); } catch {} },
  };
  const S = { scenario: store.get('scenario', 'linked'), keys: store.get('keys', 'ask') };

  const NOTES = {
    'linked': 'Both apps installed and running. Parla answers fn and does the dictation; Witty shows it in the notch.',
    'parla-closed': 'Both installed, Parla not running. Witty opens Parla in the background.',
    'parla-notready': 'Both running, but Parla has no speech model yet, so nothing can dictate until setup is done.',
    'parla-old': 'New Witty, older Parla without the link. Parla still answers fn and shows its own pill.',
    'witty-closed': 'Both installed, Witty not open. Parla works alone with its pill. Parla never opens Witty.',
    'witty-only': 'Only Witty is installed. Witty has no dictation of its own; fn offers to download Parla.',
    'parla-only': 'Only Parla is installed. Parla works as today and suggests Witty in General.',
  };

  // Witty copy is from the 0.6.0 Keys page; Parla uses are the planned ones.
  const PROVIDERS = [
    { id: 'anthropic', name: 'Anthropic', group: 'ai', w: 'Claude models for answers and every other job.', p: 'Cleanup with Claude models.', witty: true, parla: false },
    { id: 'openai', name: 'OpenAI', group: 'ai', w: 'GPT models for answers and dictation. Also the only key for the "OpenAI realtime" voice option in Settings → Voice.', p: 'Cleanup with GPT models.', witty: false, parla: true },
    { id: 'openrouter', name: 'OpenRouter', group: 'ai', w: 'One key for many models, including the open models Witty uses by default.', p: 'Cleanup with many models through one key.', witty: false, parla: false },
    { id: 'deepinfra', name: 'DeepInfra', group: 'ai', w: 'Fast open models (Qwen, DeepSeek) for answers and dictation.', p: 'Cleanup with fast open models.', witty: false, parla: false },
    { id: 'deepgram', name: 'Deepgram', group: 'extra', w: 'Faster dictation. Without it, dictation uses Apple Speech on this Mac.', p: 'Cloud transcription instead of Whisper on this Mac.', witty: false, parla: false },
    { id: 'google', name: 'Google AI Studio', group: 'extra', w: 'Gemini listening, dictation and voices.', p: 'Gemini cleanup and cloud transcription.', witty: false, parla: false },
    { id: 'composio', name: 'Composio', group: 'extra', w: 'Connected apps like Gmail, Slack and Notion.', p: null, witty: false, parla: false },
  ];
  const linkedNow = () => ['linked', 'parla-notready'].includes(S.scenario);
  const sharing = () => linkedNow() && (S.keys === 'on' || S.keys === 'conflict');
  const conflict = () => linkedNow() && S.keys === 'conflict';
  function has(p, app) {
    if (p.id === 'anthropic' && conflict()) return true;
    if (sharing() && p.id !== 'composio') return p.witty || p.parla;
    return p[app];
  }

  function wittyRow(p) {
    const set = has(p, 'witty'), inUse = p.id === 'anthropic';
    const shared = sharing() && set && p.id !== 'composio';
    return `<div class="w-krow"><div class="w-ktop"><span class="w-kname">${esc(p.name)}</span>
      ${inUse ? '<span class="badge blue">In use</span>' : '<span class="badge">Optional</span>'}
      <span class="badge ${set ? 'green' : ''}">${set ? 'Set' : 'Not set'}</span>
      ${shared ? `<span class="badge lav">${p.id === 'anthropic' && conflict() ? 'Differs from Parla' : 'Shared with Parla'}</span>` : ''}
      <span class="w-spacer"></span><a class="w-link" data-act="key">Get a key</a></div>
      <p class="w-ksub">${esc(p.w)}</p>
      <div class="w-keyline"><span class="w-input">${set ? 'Paste a new key to replace it' : 'Paste a key'}</span><button class="w-save" data-act="key">Save</button>${set ? '<span class="w-remove">Remove</span>' : ''}</div></div>`;
  }
  function parlaRow(p) {
    const set = has(p, 'parla'), shared = sharing() && set;
    return `<div class="p-row"><div><div class="p-krt"><span class="p-rt">${esc(p.name)}</span>${shared ? `<span class="p-shared">${p.id === 'anthropic' && conflict() ? '· differs from Witty' : '· Shared with Witty'}</span>` : ''}</div>
      <div class="p-rs">${esc(p.p)}</div></div>
      <span class="p-btns">${set ? '<span class="p-dots">•••••••••••</span><button class="p-btn" data-act="key">Replace…</button>' : '<button class="p-btn" data-act="key">Add…</button>'}</span></div>`;
  }

  function apply() {
    $('#scenario').value = S.scenario; $('#keys').value = S.keys;
    $('#scenarioNote').textContent = NOTES[S.scenario];
    $$('[data-when], [data-keys]').forEach(el => {
      const w = el.dataset.when ? el.dataset.when.split(' ').includes(S.scenario) : true;
      const k = el.dataset.keys ? el.dataset.keys.split(' ').includes(S.keys) : true;
      el.hidden = !(w && k);
    });
    $$('[data-lock]').forEach(el => el.classList.toggle('is-locked', S.scenario === 'linked'));
    $$('[data-lockp]').forEach(el => el.classList.toggle('is-locked', S.scenario === 'linked'));
    $$('[data-act="toggle-share"]').forEach(el => el.setAttribute('aria-checked', String(S.keys === 'on' || S.keys === 'conflict')));
    $('#wKeysAI').innerHTML = PROVIDERS.filter(p => p.group === 'ai').map(wittyRow).join('');
    $('#wKeysExtra').innerHTML = PROVIDERS.filter(p => p.group === 'extra').map(wittyRow).join('');
    $('#pKeys').innerHTML = PROVIDERS.filter(p => p.p).map(parlaRow).join('');
    go(); resetSim();
  }

  // ---------- routing ----------
  const DESIGNED = { witty: ['dictation', 'shortcuts', 'keys'], parla: ['general', 'keys'] };
  function route() {
    const [view = 'witty', sub] = location.hash.replace(/^#\/?/, '').split('/');
    return { view, sub: sub || (view === 'witty' ? 'dictation' : view === 'parla' ? 'general' : '') };
  }
  function go() {
    const { view, sub } = route();
    $$('[data-view]').forEach(v => { v.hidden = v.dataset.view !== view; });
    const host = $(`[data-view="${view}"]`);
    const shown = view === 'witty' && !DESIGNED.witty.includes(sub) ? 'other' : sub;
    if (host) $$('[data-sub]', host).forEach(s => { s.hidden = s.dataset.sub !== shown; });
    if (shown === 'other') $('#otherTitle').textContent = sub.charAt(0).toUpperCase() + sub.slice(1);
    $$('[data-tab]').forEach(t => t.classList.toggle('on', t.dataset.tab === view));
    $$('[data-nav]').forEach(t => t.classList.toggle('on', t.dataset.nav === sub));
    $$('[data-pnav]').forEach(t => t.classList.toggle('on', t.dataset.pnav === sub));
    $('#sharePrompt').hidden = !(view === 'witty' && sub === 'keys' && S.scenario === 'linked' && S.keys === 'ask');
    document.dispatchEvent(new Event('wf:route'));
  }
  addEventListener('hashchange', go);

  // ---------- toasts & actions ----------
  let toastT;
  function toast(msg) {
    const t = $('#toast'); t.textContent = msg; t.hidden = false;
    clearTimeout(toastT); toastT = setTimeout(() => { t.hidden = true; }, 2600);
  }
  const ACTIONS = {
    'download-parla': () => toast('Opens the Parla download page in your browser.'),
    'download-witty': () => toast('Opens the Witty download page in your browser.'),
    'open-parla': () => toast('Brings up Parla’s Hub.'),
    'update-parla': () => toast('Opens Parla’s updater.'),
    'open-witty': () => toast('Opens Witty. It links to Parla as soon as it starts.'),
    'key': () => toast('Paste a key. With sharing on, it is saved in both apps.'),
    'resolve': () => { setState('keys', 'on'); toast('Both apps now use the same Anthropic key.'); },
    'toggle-share': () => setState('keys', S.keys === 'on' || S.keys === 'conflict' ? 'off' : 'on'),
    'share-yes': () => { setState('keys', 'on'); toast('Shared. Each app got the keys it was missing.'); },
    'share-no': () => setState('keys', 'off'),
    'tip-close': () => { setNotch('idle'); },
  };
  document.addEventListener('click', e => {
    if (e.target.closest('.wf-ui')) return;
    const a = e.target.closest('[data-act]');
    if (a && ACTIONS[a.dataset.act]) { e.preventDefault(); ACTIONS[a.dataset.act](); }
    const s = e.target.closest('[data-sim]');
    if (s) SIM[s.dataset.sim]();
  });
  function setState(k, v) { S[k] = v; store.set(k, v); apply(); }
  $('#scenario').addEventListener('change', e => setState('scenario', e.target.value));
  $('#keys').addEventListener('change', e => setState('keys', e.target.value));

  // ---------- dictation simulator ----------
  const SENTENCE = 'Thanks for the notes. The Thursday review moved to 3 pm, and I’ll send the updated deck tonight.';
  const notch = $('#notch'), pill = $('#pill');
  const sim = { timers: [], recording: false, hands: false, password: false, wittyBox: false, fullscreen: false, crashed: false, words: 0 };
  let tipDismissed = false;
  const later = (ms, fn) => sim.timers.push(setTimeout(fn, ms));
  function clearTimers() { sim.timers.forEach(clearTimeout); sim.timers = []; clearInterval(sim.wordT); }
  function log(msg) { const li = document.createElement('li'); li.textContent = msg; $('#log').append(li); $('#log').scrollTop = 1e6; }

  function who() {
    const s = S.scenario;
    if (sim.crashed) return { app: 'Nobody', why: 'Parla quit. Witty reopens it in the background; fn works again in a second.' };
    if (s === 'linked') return { app: 'Parla', why: sim.fullscreen ? 'Parla dictates. The notch is hidden in full screen, so Parla shows its own pill.' : 'Parla dictates. Witty shows each step in the notch and Parla’s pill stays hidden.' };
    if (s === 'parla-closed') return { app: 'Nobody yet', why: 'Parla is starting. A press now shows “Starting Parla…”; the next one dictates.' };
    if (s === 'parla-notready') return { app: 'Nobody yet', why: 'Parla has no speech model, so fn shows “Finish setting up Parla”.' };
    if (s === 'parla-old') return { app: 'Parla', why: 'An older Parla can’t talk to Witty, so it shows its own pill.' };
    if (s === 'witty-only') return { app: 'Nobody', why: 'Witty can’t dictate. fn shows a “Get Parla” prompt in the notch.' };
    return { app: 'Parla', why: 'Witty isn’t running. Parla works on its own, with its pill.' };
  }
  const surface = () => (S.scenario === 'linked' && !sim.fullscreen && !sim.crashed) ? 'notch' : 'pill';
  const parlaRunning = () => !['witty-only', 'parla-closed'].includes(S.scenario) && !sim.crashed;

  function setNotch(state, label = '', text = '', tip = false) {
    notch.dataset.state = state;
    $('#nLabel').textContent = label;
    notch.classList.toggle('tall', !!text || tip);
    notch.classList.toggle('live', state === 'rec' || state === 'hands');
    notch.classList.toggle('has-act', tip);
    $('#nDTitle').textContent = label;
    $('#nDText').textContent = text;
    $('#nAct').hidden = $('#nX').hidden = !tip; $('#nAct').textContent = 'Get Parla'; $('#nAct').dataset.act = 'download-parla';
  }
  function setPill(state, label = '', textOnly = false) {
    pill.dataset.state = state; $('#pLabel').textContent = label;
    pill.classList.toggle('text-only', textOnly);
    const idleVisible = parlaRunning() && state === 'idle' && !(S.scenario === 'linked' && !sim.fullscreen && !sim.crashed);
    $('#pillIdle').hidden = !idleVisible;
  }
  // label = Witty's compact title; text = live words (taller layout)
  function show(state, label, text = '') {
    const w = who();
    if (surface() === 'notch') { setPill('idle'); setNotch(state, label, text); }
    else {
      setNotch('idle');
      if (state === 'idle') return setPill('idle');
      const pillLabel = { Dictating: 'Listening', 'Dictating (hands-free)': 'Hands-free' }[label] || label;
      setPill(state, text ? text : pillLabel, !!text || state !== 'rec');
    }
  }
  function renderWho() { const w = who(); $('#whoFn').textContent = w.app; $('#whoWhy').textContent = w.why; }

  function resetSim() {
    clearTimers();
    Object.assign(sim, { recording: false, hands: false, crashed: false, words: 0 });
    $('#fnKey').classList.remove('down');
    $('#log').innerHTML = ''; $('#pwField').hidden = !sim.password;
    $('#docTitle').textContent = sim.wittyBox ? 'Witty — Ask anything' : 'Re: Thursday review';
    renderWho(); setNotch('idle'); setPill('idle');
  }

  function start(hands = false) {
    if (sim.recording) return;
    clearTimers(); renderWho();
    const w = who();
    if (S.scenario === 'witty-only') {
      setPill('idle'); setNotch('tip', 'Dictation needs Parla', 'Install it to dictate with fn.', true);
      log('fn down → Witty has no dictation, so it offers Parla in the notch.'); later(6000, () => notch.dataset.state === 'tip' && setNotch('idle')); return;
    }
    if (S.scenario === 'parla-closed') {
      setNotch('busy', 'Starting Parla…'); log('fn down → Parla is still opening. Nothing is recorded.');
      later(1500, () => { setNotch('done', 'Parla is ready'); log('Parla is up. The next fn press dictates.'); later(1200, () => setNotch('idle')); }); return;
    }
    if (S.scenario === 'parla-notready') {
      setNotch('err', 'Finish setting up Parla', 'Download a speech model in Parla.'); $('#nAct').textContent = 'Open Parla'; $('#nAct').dataset.act = 'open-parla'; $('#nAct').hidden = false; notch.classList.add('has-act');
      log('fn down → Parla isn’t ready, and tells Witty to show why.'); later(4000, () => setNotch('idle')); return;
    }
    if (sim.password) {
      show('err', w.app === 'Parla' ? 'Can’t dictate into a password field' : 'Can’t dictate into a password field');
      log(`fn down → ${w.app} sees a password field and refuses.`); later(1800, () => show('idle')); return;
    }
    sim.recording = true; sim.hands = hands; sim.words = 0;
    const title = hands ? 'Dictating (hands-free)' : 'Dictating';
    log(`${hands ? 'fn + Space' : 'fn down'} → ${w.app} starts recording.`);
    if (w.app === 'Parla' && surface() === 'notch') log('Parla → Witty: “listening”. Witty widens the notch; Parla’s pill stays hidden.');
    if (surface() === 'pill') log('Parla shows its own pill at the bottom of the screen.');
    show(hands ? 'hands' : 'rec', title);
    const words = SENTENCE.split(' ');
    later(700, () => {
      sim.wordT = setInterval(() => {
        if (sim.words < words.length) sim.words++;
        show(sim.hands ? 'hands' : 'rec', title, words.slice(0, sim.words).join(' '));
      }, 230);
    });
    if (sim.crashMid) { sim.crashMid = false; later(1700, crash); }
  }
  function stop(short) {
    if (!sim.recording) return;
    clearTimers(); sim.recording = false;
    const w = who();
    if (short || sim.words < 2) { show('err', 'No speech heard'); log(`fn up → ${w.app}: nothing was said, nothing typed.`); later(1600, () => show('idle')); return; }
    log('fn up → Parla transcribes on this Mac, then cleans up.');
    show('busy', 'Cleaning up');
    later(1000, () => {
      const target = sim.wittyBox ? 'Witty’s text box' : 'Mail';
      show('done', 'Inserted');
      log(`${w.app} types the text into ${target}.${w.app === 'Parla' && surface() === 'notch' ? ' Witty shows “Inserted”.' : ''}`);
      const p = $('#docText'); p.querySelectorAll('.just-typed').forEach(n => n.classList.remove('just-typed'));
      const span = document.createElement('span'); span.className = 'just-typed'; span.textContent = SENTENCE + ' ';
      p.append(span); later(60, () => span.classList.remove('just-typed'));
      later(1300, () => {
        show('idle');
      });
    });
  }
  function crash() {
    if (!sim.recording) return;
    clearTimers(); sim.recording = false;
    setNotch('err', 'Parla stopped · recording lost');
    log('Parla quits mid-recording. The link drops; Witty shows “Parla stopped”.');
    sim.crashed = true; renderWho();
    later(1800, () => { setNotch('busy', 'Restarting Parla…'); log('Witty reopens Parla in the background.'); });
    later(3300, () => { sim.crashed = false; renderWho(); setNotch('idle'); setPill('idle'); log('Parla is back. fn dictates again.'); });
  }

  const fnKey = $('#fnKey'); let downAt = 0;
  fnKey.addEventListener('pointerdown', e => {
    e.preventDefault(); fnKey.classList.add('down'); downAt = performance.now();
    if (sim.hands && sim.recording) { sim.hands = false; stop(false); return; }
    start(false);
  });
  const up = () => { if (!fnKey.classList.contains('down')) return; fnKey.classList.remove('down'); if (sim.recording && !sim.hands) stop(performance.now() - downAt < 250); };
  fnKey.addEventListener('pointerup', up); fnKey.addEventListener('pointerleave', up);

  const SIM = {
    handsfree: () => { if (!sim.recording) start(true); },
    nospeech: () => { start(false); later(150, () => stop(true)); },
    password: () => { sim.password = !sim.password; resetSim(); log(sim.password ? 'A password field is focused now. Press fn.' : 'Password field closed.'); },
    crash: () => { sim.crashed = false; renderWho(); sim.crashMid = true; start(false); log('(Parla will quit in a moment while you are speaking.)'); },
    fullscreen: () => { sim.fullscreen = !sim.fullscreen; resetSim(); log(sim.fullscreen ? 'A full-screen app is in front. Witty tells Parla “notch hidden”.' : 'Full screen ended. Witty tells Parla “notch available”.'); },
    reset: () => { Object.assign(sim, { password: false, wittyBox: false, fullscreen: false }); tipDismissed = false; $('#docText').innerHTML = 'Hi Sam,<br><br>'; resetSim(); },
  };

  if (!location.hash) location.replace('#/witty/dictation');
  apply();
})();
