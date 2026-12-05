#!/usr/bin/env node
// herdr-pane.js: show a factory step in a herdr pane, running watch-step.js there.
//
// Usage: node herdr-pane.js <path/to/.factory/runs/<ticket>/<step>.jsonl> [--full]
//
// Layout, in the herdr session this runs in (HERDR_ENV=1), one grid for the whole run:
//   workspace "factory · <repo>"  one per repository, created in the background when missing
//     tab "steps"                 one grid, all panes visible at once:
//       ┌───────────┬──────────┐
//       │ implement │ review   │  implement: implement and fix steps
//       │           ├──────────┤  review:    review steps
//       │           │ test     │  test:      test steps
//       └───────────┴──────────┘
// Every step of its kind, for every ticket, reuses its pane: each starts with a "#<ticket> <step>"
// header below the last, so the pane's scrollback holds the run's history.
//
// Prints the pane id. Exits 1 on any herdr failure, so the caller can fall back to another window.
// Environment: FACTORY_HERDR_BIN (default herdr), FACTORY_HERDR_ARGS (extra global arguments, such
// as --session <name>, used by tests).

'use strict';
const { execFileSync } = require('child_process');
const path = require('path');

const args = process.argv.slice(2);
const logArg = args.find((a) => !a.startsWith('--'));
if (!logArg) { console.error('usage: node herdr-pane.js <step>.jsonl [--full]'); process.exit(2); }
const log = path.resolve(logArg);
const step = path.basename(log, '.jsonl');
const lane = /^(implement|fix)/.test(step) ? 'implement' : /^review/.test(step) ? 'review' : /^test/.test(step) ? 'test' : step;
const watcher = path.join(__dirname, 'watch-step.js');
const bin = process.env.FACTORY_HERDR_BIN || 'herdr';
const globalArgs = (process.env.FACTORY_HERDR_ARGS || '').split(/\s+/).filter(Boolean);

function herdr(...a) {
  const out = execFileSync(bin, [...globalArgs, ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000 });
  return out.trim() ? JSON.parse(out).result : {}; // pane run prints nothing on success
}
const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

try {
  const root = execFileSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8', cwd: path.dirname(log) }).trim();
  const cwd = path.resolve(root);
  const wsLabel = 'factory · ' + path.basename(cwd);
  const tabLabel = 'steps';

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
  let pane = panes.find((p) => p.label === lane);
  let isNew = false;
  if (!pane) {
    let id = freshPane || (panes.length === 1 && !panes[0].label ? panes[0].pane_id : null);
    if (!id) {
      const last = panes[panes.length - 1];
      const made = herdr('pane', 'split', '--pane', last.pane_id, '--direction', panes.length === 1 ? 'right' : 'down',
        '--cwd', cwd, '--no-focus');
      id = made.pane.pane_id;
    }
    herdr('pane', 'rename', id, lane);
    pane = { pane_id: id };
    isNew = true;
  }
  if (isNew) sleep(800); // let a new pane's shell reach its prompt

  const cmd = ['node', `"${watcher}"`, '--fresh', ...(args.includes('--full') ? ['--full'] : []), `"${log}"`].join(' ');
  herdr('pane', 'run', pane.pane_id, cmd);

  console.log(pane.pane_id);
} catch (err) {
  console.error('herdr-pane: ' + String(err.stderr || err.message || err).trim().split('\n')[0]);
  process.exit(1);
}
