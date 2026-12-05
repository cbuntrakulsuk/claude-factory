#!/usr/bin/env node
// Stand-in for the herdr app's CLIs in the tests, both herdr-app and hc:
//   node fake-herdr-app.js <state.json> <herdr-app or hc arguments...>
// Keeps spaces, tabs and panes in the state file, answers in herdr-app's JSON shape, and appends each
// call to <state.json>.calls so the tests can check what was asked.

'use strict';
const fs = require('fs');
const [stateFile, ...a] = process.argv.slice(2);
let st = { spaces: [], n: 0 };
try { st = JSON.parse(fs.readFileSync(stateFile, 'utf8')); } catch { /* first call */ }
fs.appendFileSync(stateFile + '.calls', a.join(' ') + '\n');

const opt = (name) => { const i = a.indexOf('--' + name); return i >= 0 ? a[i + 1] : undefined; };
const out = (result) => { fs.writeFileSync(stateFile, JSON.stringify(st)); console.log(JSON.stringify(result)); };
const term = () => ({ pane: 'p' + ++st.n, terminal: 't' + ++st.n, status: null, app: null, name: null });
const findPane = (id) => {
  for (const s of st.spaces) for (const t of s.tabs) if (t.terminals.some((x) => x.pane === id)) return t;
  return null;
};

if (a[0] === 'ls') out({ spaces: st.spaces });
else if (a[0] === 'keys' || a[0] === 'send') out({ status: null, turn: 0 });
else if (a[0] === 'do') {
  switch (a[1]) {
    case 'space.new': {
      const first = term();
      const s = { id: 'sp' + ++st.n, name: opt('name'), folder: opt('folder'), tabs: [{ id: 'tb' + ++st.n, name: opt('tab'), terminals: [first] }] };
      st.spaces.push(s);
      out({ space: s.id, tab: s.tabs[0].id, terminal: first.terminal });
      break;
    }
    case 'pane.split': {
      const tab = findPane(opt('pane'));
      if (!tab) { out({ error: `no pane "${opt('pane')}"` }); process.exit(1); }
      const t = term();
      tab.terminals.push(t);
      out({ pane: t.pane, terminal: t.terminal });
      break;
    }
    case 'pane.rename': out({ ok: true }); break;
    case 'pane.close':
      for (const s of st.spaces) for (const t of s.tabs) t.terminals = t.terminals.filter((x) => x.pane !== opt('pane'));
      out({ ok: true });
      break;
    default: console.error('fake-herdr-app: unknown command ' + a.join(' ')); process.exit(2);
  }
} else { console.error('fake-herdr-app: unknown command ' + a.join(' ')); process.exit(2); }
