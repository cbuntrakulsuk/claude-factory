#!/usr/bin/env node
// Stand-in for the herdr CLI in the tests: node fake-herdr.js <state.json> <herdr arguments...>
// Keeps workspaces, tabs and panes in the state file, answers in herdr's JSON shape, and appends
// each call to <state.json>.calls so the tests can check what was asked.

'use strict';
const fs = require('fs');
const [stateFile, ...a] = process.argv.slice(2);
let st = { ws: [], tabs: [], panes: [], n: 0 };
try { st = JSON.parse(fs.readFileSync(stateFile, 'utf8')); } catch { /* first call */ }
fs.appendFileSync(stateFile + '.calls', a.join(' ') + '\n');

const opt = (name) => { const i = a.indexOf(name); return i >= 0 ? a[i + 1] : undefined; };
const out = (result) => { fs.writeFileSync(stateFile, JSON.stringify(st)); if (result) console.log(JSON.stringify({ id: 'cli', result })); };
const newPane = (tab, label) => {
  const p = { pane_id: tab.workspace_id + ':p' + ++st.n, tab_id: tab.tab_id, workspace_id: tab.workspace_id };
  if (label) p.label = label;
  st.panes.push(p); return p;
};
const newTab = (wsId, label) => {
  const t = { tab_id: wsId + ':t' + ++st.n, workspace_id: wsId, label, number: st.n };
  st.tabs.push(t); return t;
};

switch (a[0] + ' ' + a[1]) {
  case 'workspace list': out({ workspaces: st.ws }); break;
  case 'workspace create': {
    const w = { workspace_id: 'w' + ++st.n, label: opt('--label') };
    st.ws.push(w);
    const t = newTab(w.workspace_id, '1');
    out({ workspace: w, tab: t, root_pane: newPane(t) });
    break;
  }
  case 'tab list': out({ tabs: st.tabs.filter((t) => t.workspace_id === opt('--workspace')) }); break;
  case 'tab create': { const t = newTab(opt('--workspace'), opt('--label')); out({ tab: t, root_pane: newPane(t) }); break; }
  case 'tab rename': { const t = st.tabs.find((x) => x.tab_id === a[2]); t.label = a[3]; out({ tab: t }); break; }
  case 'tab close': st.tabs = st.tabs.filter((t) => t.tab_id !== a[2]); st.panes = st.panes.filter((p) => p.tab_id !== a[2]); out({ type: 'ok' }); break;
  case 'pane list': out({ panes: st.panes.filter((p) => p.workspace_id === opt('--workspace')) }); break;
  case 'pane split': {
    const from = st.panes.find((p) => p.pane_id === opt('--pane'));
    out({ pane: newPane(st.tabs.find((t) => t.tab_id === from.tab_id)) });
    break;
  }
  case 'pane rename': { const p = st.panes.find((x) => x.pane_id === a[2]); p.label = a[3]; out({ pane: p }); break; }
  case 'pane run': out(null); break; // the real CLI prints nothing on success
  default: console.error('fake-herdr: unknown command ' + a.join(' ')); process.exit(2);
}
