#!/usr/bin/env node
// herdr-pane.js: show a factory step in a herdr pane, running watch-step.js there.
//
// Usage: node herdr-pane.js <path/to/.factory/runs/<ticket>/<step>.jsonl> [--full]
//
// Layout, one grid for the whole run, in a space (workspace) of its own, opened in the background:
//   space "factory · <repo>"      one per repository, created when missing
//     tab "steps"                 one grid, all panes visible at once:
//       ┌───────────┬──────────┐
//       │ implement │ review   │  implement: implement and fix steps
//       │           ├──────────┤  review:    review steps
//       │           │ test     │  test:      test steps
//       └───────────┴──────────┘
// Every step of its kind, for every ticket, reuses its pane: each starts with a "#<ticket> <step>"
// header below the last, so the pane's scrollback holds the run's history.
//
// Two kinds of herdr:
//   - the herdr app (herdr-app and herdr-core's `hc`), when HC_TERMINAL_ID is set. Pane names don't
//     show in `herdr-app ls`, so the panes it made are kept in .factory/runs/herdr-app.json.
//   - standalone herdr (the `herdr` CLI), when HERDR_ENV=1.
//
// Prints the pane id. Exits 1 on any herdr failure, so the caller can fall back to another window.
// Environment: FACTORY_HERDR_BIN (default herdr), FACTORY_HERDR_ARGS (extra global arguments, such
// as --session <name>, used by tests); for the app, FACTORY_HERDR_APP_BIN (default herdr-app),
// FACTORY_HC_BIN (default hc) and FACTORY_HERDR_APP_ARGS (arguments put first on both, used by tests).

'use strict';
const { execFileSync } = require('child_process');
const path = require('path');

const args = process.argv.slice(2);
const logArg = args.find((a) => !a.startsWith('--'));
if (!logArg) { console.error('usage: node herdr-pane.js <step>.jsonl [--full]'); process.exit(2); }
const log = path.resolve(logArg);
const step = path.basename(log, '.jsonl');
const laneName = /^(implement|fix)/.test(step) ? 'implement' : /^review/.test(step) ? 'review' : /^test/.test(step) ? 'test' : step;
const watcher = path.join(__dirname, 'watch-step.js');
const bin = process.env.FACTORY_HERDR_BIN || 'herdr';
const globalArgs = (process.env.FACTORY_HERDR_ARGS || '').split(/\s+/).filter(Boolean);

function herdr(...a) {
  const out = execFileSync(bin, [...globalArgs, ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000 });
  return out.trim() ? JSON.parse(out).result : {}; // pane run prints nothing on success
}
const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

const fs = require('fs');
const appArgs = (process.env.FACTORY_HERDR_APP_ARGS || '').split(/\s+/).filter(Boolean);
const useApp = Boolean(process.env.FACTORY_HERDR_APP_ARGS || (process.env.HC_TERMINAL_ID && !process.env.FACTORY_HERDR_ARGS));
const watchCmd = () => ['node', `"${watcher}"`, '--fresh', ...(args.includes('--full') ? ['--full'] : []), `"${log}"`].join(' ');

function call(binary, a) {
  return execFileSync(binary, [...appArgs, ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, windowsHide: true });
}
function app(...a) {
  const out = call(process.env.FACTORY_HERDR_APP_BIN || 'herdr-app', a);
  const res = out.trim() ? JSON.parse(out) : {};
  if (res.error) throw new Error(res.error);
  return res;
}
const hc = (...a) => call(process.env.FACTORY_HC_BIN || 'hc', a);

// The herdr app: a space with one "steps" tab, its panes remembered in .factory/runs/herdr-app.json.
function showInApp(cwd, spaceName) {
  const memo = path.join(cwd, '.factory', 'runs', 'herdr-app.json');
  let saved = {};
  try { saved = JSON.parse(fs.readFileSync(memo, 'utf8')); } catch { /* first step */ }

  const spaces = app('ls').spaces || [];
  let space = spaces.find((s) => s.id === saved.space) || spaces.find((s) => s.name === spaceName);
  const panesOf = (sp) => (sp ? sp.tabs.flatMap((t) => t.terminals.map((x) => ({ pane: x.pane, terminal: x.terminal }))) : []);
  let live = panesOf(space);
  let lanes = {};
  if (space && space.id === saved.space) {
    for (const [k, v] of Object.entries(saved.lanes || {})) {
      if (live.some((x) => x.pane === v.pane && x.terminal === v.terminal)) lanes[k] = v;
    }
  }
  if (!space) {
    const made = app('do', 'space.new', '--name', spaceName, '--folder', cwd, '--tab', 'steps', '--focus', 'false');
    space = (app('ls').spaces || []).find((s) => s.id === made.space);
    live = panesOf(space);
    lanes = {};
  }
  const fresh = new Set();
  const split = (from, direction) => {
    const made = app('do', 'pane.split', '--direction', direction, '--pane', from.pane);
    fresh.add(made.pane);
    return { pane: made.pane, terminal: made.terminal };
  };
  const ensure = (lane) => {
    if (lanes[lane]) return lanes[lane];
    let p;
    if (lane === 'implement') {
      const taken = new Set(Object.values(lanes).map((v) => v.pane));
      p = live.find((x) => !taken.has(x.pane));
      if (p) fresh.add(p.pane);
      else p = split(Object.values(lanes)[0], 'down');
    } else if (lane === 'review') {
      p = split(ensure('implement'), 'right');
    } else { // test
      p = split(ensure('review'), 'down');
    }
    try { app('do', 'pane.rename', '--pane', p.pane, '--name', lane); } catch { /* the name is only a label */ }
    lanes[lane] = p;
    return p;
  };
  const lane = ['implement', 'review', 'test'].includes(laneName) ? laneName : 'implement';
  const p = ensure(lane);
  fs.writeFileSync(memo, JSON.stringify({ space: space.id, lanes }, null, 2) + '\n');

  if (fresh.has(p.pane)) sleep(800); // let a new pane's shell reach its prompt
  else { try { hc('keys', p.terminal, 'ctrl+c'); } catch { /* nothing to stop */ } } // an earlier watcher left running
  hc('send', p.terminal, watchCmd());
  return p.pane;
}

try {
  const root = execFileSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8', cwd: path.dirname(log) }).trim();
  const cwd = path.resolve(root);
  const wsLabel = 'factory · ' + path.basename(cwd);
  const tabLabel = 'steps';
  if (useApp) { console.log(showInApp(cwd, wsLabel)); process.exit(0); }

  // Workspace: find it, or create it and use its first tab for the grid.
  let ws = herdr('workspace', 'list').workspaces.find((w) => w.label === wsLabel);
  let tab, freshPane = null;
  if (!ws) {
    const made = herdr('workspace', 'create', '--cwd', cwd, '--label', wsLabel, '--no-focus');
    ws = made.workspace;
    tab = herdr('tab', 'rename', made.tab.tab_id, tabLabel).tab || { ...made.tab, label: tabLabel };
    freshPane = made.root_pane.pane_id;
  }
  const wsId = ws.workspace_id;

  // Grid tab: find it, or create it in the background.
  const tabs = herdr('tab', 'list', '--workspace', wsId).tabs;
  tab = tab || tabs.find((t) => t.label === tabLabel);
  if (!tab) {
    const made = herdr('tab', 'create', '--workspace', wsId, '--label', tabLabel, '--cwd', cwd, '--no-focus');
    tab = made.tab;
    freshPane = made.root_pane.pane_id;
  }

  // Pane for this kind of step: reuse it, else use the tab's fresh pane, else split: review to the
  // right of implement, test below review.
  const panes = herdr('pane', 'list', '--workspace', wsId).panes.filter((p) => p.tab_id === tab.tab_id);
  let pane = panes.find((p) => p.label === laneName);
  let isNew = false;
  if (!pane) {
    let id = freshPane || (panes.length === 1 && !panes[0].label ? panes[0].pane_id : null);
    if (!id) {
      const last = panes[panes.length - 1];
      const made = herdr('pane', 'split', '--pane', last.pane_id, '--direction', panes.length === 1 ? 'right' : 'down',
        '--cwd', cwd, '--no-focus');
      id = made.pane.pane_id;
    }
    herdr('pane', 'rename', id, laneName);
    pane = { pane_id: id };
    isNew = true;
  }
  if (isNew) sleep(800); // let a new pane's shell reach its prompt

  herdr('pane', 'run', pane.pane_id, watchCmd());

  console.log(pane.pane_id);
} catch (err) {
  console.error('herdr-pane: ' + String(err.stderr || err.message || err).trim().split('\n')[0]);
  process.exit(1);
}
