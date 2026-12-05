#!/usr/bin/env node
// Stand-in for the herdr app's CLIs in the tests, both herdr-app and hc:
//   node fake-herdr-app.js <state.json> <herdr-app or hc arguments...>
// Keeps spaces, tabs and panes in the state file, answers in herdr-app's JSON shape, and appends each
// call to <state.json>.calls so the tests can check what was asked.

'use strict';
const fs = require('fs');
const [stateFile, ...a] = process.argv.slice(2);
let st = { spaces: [], n: 0, parked: {} };
try { st = JSON.parse(fs.readFileSync(stateFile, 'utf8')); } catch { /* first call */ }
fs.appendFileSync(stateFile + '.calls', a.join(' ') + '\n');

const opt = (name) => { const i = a.indexOf('--' + name); return i >= 0 ? a[i + 1] : undefined; };
const out = (result) => { fs.writeFileSync(stateFile, JSON.stringify(st)); console.log(JSON.stringify(result)); };
const term = (argv) => ({ pane: 'p' + ++st.n, terminal: 't' + ++st.n, status: null, app: null, name: null, argv: argv || 'shell' });
const findPane = (id) => {
  for (const s of st.spaces) for (const t of s.tabs) if (t.terminals.some((x) => x.pane === id)) return t;
  return null;
};
const where = (term) => {
  for (const s of st.spaces) for (const t of s.tabs) if (t.terminals.some((x) => x.terminal === term)) return { s, t };
  return null;
};
st.parked = st.parked || {};

if (a[0] === 'ls') out({ spaces: st.spaces });
else if (a[0] === 'keys' || a[0] === 'send') out({ status: null, turn: 0 });
else if (a[0] === 'get') { // hc get: the herdr.space and herdr.tab labels of where it is shown
  const w = where(a[1]);
  if (!w && !st.parked[a[1]]) { console.error('no terminal'); process.exit(3); }
  out({ address: a[1], labels: w ? { 'herdr.space': w.s.id, 'herdr.tab': w.t.id } : {} });
} else if (a[0] === 'label') { // hc label: a parked terminal labelled with a space and tab is shown there
  const l = Object.fromEntries(a.slice(2).map((kv) => kv.split('=')));
  const x = st.parked[a[1]];
  const s = st.spaces.find((y) => y.id === l['herdr.space']);
  const t = s && s.tabs.find((y) => y.id === l['herdr.tab']);
  if (x && t) { t.terminals.push({ ...x, pane: 'adopt:p:' + a[1] }); delete st.parked[a[1]]; }
  out({ ok: true });
}
else if (a[0] === 'do') {
  switch (a[1]) {
    case 'space.new': {
      const first = term(opt('argv'));
      const s = { id: 'sp' + ++st.n, name: opt('name'), folder: opt('folder'), tabs: [{ id: 'tb' + ++st.n, name: opt('tab'), terminals: [first] }] };
      st.spaces.push(s);
      out({ space: s.id, tab: s.tabs[0].id, terminal: first.terminal });
      break;
    }
    case 'pane.split': {
      const tab = findPane(opt('pane'));
      if (!tab) { out({ error: `no pane "${opt('pane')}"` }); process.exit(1); }
      const t = term(opt('argv'));
      tab.terminals.push(t);
      out({ pane: t.pane, terminal: t.terminal });
      break;
    }
    case 'pane.rename': case 'pane.focus': case 'space.select': out({ ok: true }); break;
    case 'terminal.park': { // takes the pane away; an emptied tab, and an emptied space, close
      const w = where(opt('terminal'));
      if (!w) { out({ error: 'not shown' }); process.exit(1); }
      st.parked[opt('terminal')] = w.t.terminals.find((x) => x.terminal === opt('terminal'));
      w.t.terminals = w.t.terminals.filter((x) => x.terminal !== opt('terminal'));
      w.s.tabs = w.s.tabs.filter((t) => t.terminals.length);
      st.spaces = st.spaces.filter((s) => s.tabs.length);
      out({ pending: true, terminal: opt('terminal') });
      break;
    }
    case 'pane.swap': {
      const tab = findPane(opt('pane'));
      const i = tab.terminals.findIndex((x) => x.pane === opt('pane'));
      const j = tab.terminals.findIndex((x) => x.pane === opt('target'));
      [tab.terminals[i], tab.terminals[j]] = [tab.terminals[j], tab.terminals[i]];
      out({ ok: true });
      break;
    }
    case 'pane.close':
      for (const s of st.spaces) for (const t of s.tabs) t.terminals = t.terminals.filter((x) => x.pane !== opt('pane'));
      out({ ok: true });
      break;
    default: console.error('fake-herdr-app: unknown command ' + a.join(' ')); process.exit(2);
  }
} else { console.error('fake-herdr-app: unknown command ' + a.join(' ')); process.exit(2); }
