#!/usr/bin/env node
// herdr-pane.js: show a factory step in a herdr pane, running watch-step.js there (in the herdr app,
// through the pane's watch-lane.js; see showInApp).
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
const waitFor = (what, fn, ms = 6000) => {
  for (const end = Date.now() + ms; ; sleep(150)) {
    const v = fn();
    if (v) return v;
    if (Date.now() > end) throw new Error('timed out waiting for ' + what);
  }
};

// The herdr app: a space with one "steps" tab, its panes remembered in .factory/runs/herdr-app.json.
// Each pane's program is watch-lane.js, started by herdr itself (no shell), so the pane shows only
// the steps. A step is handed to its pane through .factory/runs/herdr-lanes/<lane>.json.
//
// The orchestrator (the Claude Code session that runs the factory, $HC_TERMINAL_ID) moves into the
// grid on its first step, on the left, and the space is shown, so the whole run is on one screen:
//   ┌──────────────┬───────────────┐
//   │ orchestrator │ implement     │
//   │              ├───────┬───────┤
//   │              │ review│ test  │
//   └──────────────┴───────┴───────┘
// If it was the only pane of its tab, a shell is left in its place, so that tab and space stay open.
// If the person moves it back, it is left where they put it. A later run's orchestrator sends the
// earlier one back to the tab it came from, when that is still open. FACTORY_HERDR_MOVE=0: never move.
function showInApp(cwd, spaceName) {
  const runs = path.join(cwd, '.factory', 'runs');
  const memo = path.join(runs, 'herdr-app.json');
  let saved = {};
  try { saved = JSON.parse(fs.readFileSync(memo, 'utf8')); } catch { /* first step */ }
  const laneFile = (lane) => path.join(runs, 'herdr-lanes', lane + '.json');
  const laneArgv = (lane) => JSON.stringify([process.execPath, path.join(__dirname, 'watch-lane.js'), laneFile(lane)]);

  const ls = () => app('ls').spaces || [];
  const panesOf = (sp) => (sp ? sp.tabs.flatMap((t) => t.terminals.map((x) => ({ pane: x.pane, terminal: x.terminal, tab: t.id }))) : []);
  let space = ls().find((s) => s.id === saved.space) || ls().find((s) => s.name === spaceName);
  let live = panesOf(space);
  const isLive = (v) => live.some((x) => x.pane === v.pane && x.terminal === v.terminal);
  const lanes = {}, stale = [];
  if (space && space.id === saved.space) {
    for (const [k, v] of Object.entries(saved.lanes || {})) {
      if (!isLive(v)) continue;
      if (saved.version === 2) lanes[k] = v; else stale.push(v); // a shell from before the panes ran watch-lane.js
    }
  }
  const name = (p, n) => { try { app('do', 'pane.rename', '--pane', p.pane, '--name', n); } catch { /* only a label */ } };
  if (!space) {
    const made = app('do', 'space.new', '--name', spaceName, '--folder', cwd, '--tab', 'steps', '--argv', laneArgv('implement'), '--focus', 'false');
    space = ls().find((s) => s.id === made.space);
    live = panesOf(space);
    lanes.implement = live.find((x) => x.terminal === made.terminal);
    name(lanes.implement, 'implement');
  }
  const orch = process.env.FACTORY_HERDR_MOVE === '0' ? '' : process.env.HC_TERMINAL_ID || '';
  let withOrch = Boolean(orch) && live.some((x) => x.terminal === orch);
  const split = (from, direction, lane) => {
    const made = app('do', 'pane.split', '--direction', direction, '--pane', from.pane, '--argv', laneArgv(lane));
    const p = { pane: made.pane, terminal: made.terminal };
    name(p, lane);
    return p;
  };
  const ensure = (lane) => {
    if (lanes[lane]) return lanes[lane];
    if (lane === 'implement') {
      const from = live.find((x) => x.terminal === orch) || live.find((x) => !stale.some((s) => s.pane === x.pane)) || live[0];
      lanes[lane] = split(from, 'right', lane);
    } else if (lane === 'review') {
      lanes[lane] = split(ensure('implement'), withOrch ? 'down' : 'right', lane);
    } else { // test
      lanes[lane] = split(ensure('review'), withOrch ? 'right' : 'down', lane);
    }
    return lanes[lane];
  };
  const impl = ensure('implement');
  for (const v of stale) {
    if (v.terminal !== orch) { try { app('do', 'pane.close', '--pane', v.pane); } catch { /* already gone */ } }
  }

  // Move a terminal to a tab: take its pane away, then label it with the tab, which herdr shows it in
  // (to the right of what is there). If labelling fails, it is put back where it was.
  const findTerm = (t) => {
    for (const sp of ls()) {
      for (const tb of sp.tabs) {
        const x = tb.terminals.find((y) => y.terminal === t);
        if (x) return { space: sp.id, tab: tb.id, pane: x.pane, alone: tb.terminals.length === 1 };
      }
    }
    return null;
  };
  const moveTerm = (t, from, toSpace, toTab) => {
    app('do', 'terminal.park', '--terminal', t);
    try {
      waitFor('the terminal to leave its pane', () => !(JSON.parse(hc('get', t)).labels || {})['herdr.space']);
      hc('label', t, 'herdr.space=' + toSpace, 'herdr.tab=' + toTab);
      return waitFor('the terminal to show in its new tab', () => {
        const w = findTerm(t);
        return w && w.tab === toTab && w;
      });
    } catch (err) {
      try { hc('label', t, 'herdr.space=' + from.space, 'herdr.tab=' + from.tab); } catch { /* nothing more to try */ }
      throw err;
    }
  };

  // Move the orchestrator in, once: not when it already is here, and not again once moved.
  let movedOrch = saved.orchestrator === orch || withOrch ? orch || undefined : undefined;
  let orchFrom = movedOrch && saved.orchestrator === orch ? saved.orchestrator_from : undefined;
  if (orch && !withOrch && saved.orchestrator !== orch) {
    const where = findTerm(orch);
    if (where) { // else it has no pane (a sub-agent), so there is nothing to move
      try {
        // An earlier run's orchestrator goes back to the tab it came from, if that is still open.
        const prev = saved.orchestrator && live.some((x) => x.terminal === saved.orchestrator) && saved.orchestrator_from;
        if (prev && ls().some((sp) => sp.id === prev.space && sp.tabs.some((tb) => tb.id === prev.tab))) {
          try { moveTerm(saved.orchestrator, findTerm(saved.orchestrator), prev.space, prev.tab); } catch { /* leave it */ }
        }
        // The orchestrator goes left of implement; review and test are made again below it.
        for (const k of ['review', 'test']) {
          if (lanes[k]) { try { app('do', 'pane.close', '--pane', lanes[k].pane); } catch { /* gone */ } delete lanes[k]; }
        }
        if (where.alone) app('do', 'pane.split', '--direction', 'down', '--pane', where.pane);
        const p = moveTerm(orch, where, space.id, findTerm(impl.terminal).tab);
        app('do', 'pane.swap', '--pane', p.pane, '--target', impl.pane);
        name(p, 'orchestrator');
        app('do', 'space.select', '--id', space.id);
        try { app('do', 'pane.focus', '--pane', p.pane); } catch { /* still shown */ }
        withOrch = true;
      } catch (err) {
        console.error('herdr-pane: the orchestrator stays where it is: ' + String(err.message || err).split('\n')[0]);
      }
      movedOrch = orch; // moved, or tried: either way, not again
      orchFrom = { space: where.space, tab: where.tab };
    }
  }

  const lane = ['implement', 'review', 'test'].includes(laneName) ? laneName : 'implement';
  const p = ensure(lane);
  for (const v of Object.values(lanes)) delete v.tab;
  fs.writeFileSync(memo, JSON.stringify({ version: 2, space: space.id, lanes, orchestrator: movedOrch, orchestrator_from: orchFrom }, null, 2) + '\n');

  // Hand the step to the pane's watch-lane.js.
  let seq = 0;
  try { seq = JSON.parse(fs.readFileSync(laneFile(lane), 'utf8')).seq || 0; } catch { /* the lane's first step */ }
  fs.mkdirSync(path.dirname(laneFile(lane)), { recursive: true });
  fs.writeFileSync(laneFile(lane), JSON.stringify({ seq: seq + 1, log, full: args.includes('--full'), at: Date.now() }) + '\n');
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
