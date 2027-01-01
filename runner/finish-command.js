'use strict';
const fs = require('fs');
const path = require('path');
const execFile = require('util').promisify(require('child_process').execFile);
const { places, readJson, slashes, loadSettings, withoutSecrets, lastLines } = require('./common.js');
const { writeWhole } = require('./process-lock.js');
const { docs, report } = require('./command-report.js');

async function gh(main, ...args) {
  const bin = process.env.FACTORY_GH_BIN || 'gh';
  const options = { cwd: main, timeout: 15000, windowsHide: true, maxBuffer: 1 << 26 };
  try {
    const r = await (bin.endsWith('.js') ? execFile(process.execPath, [bin, ...args], options) : execFile(bin, args, options));
    return r.stdout.trim();
  } catch (e) {
    throw new Error(lastLines(e.stderr || e.stdout || e.code?.toString() || 'gh timed out', 2));
  }
}

// Retry the whole operation, including checking whether a lost response hid a success.
async function attempt(record, name, action) {
  for (let i = 0; i < 2; i++) {
    try { return await action(); } catch (e) {
      if (i) (record.github_errors ||= []).push(name + ': ' + e.message);
    }
  }
}

const progress = ['factory:implementing', 'factory:reviewing', 'factory:testing', 'factory:fixing'];
const requested = new WeakMap();
async function labels(main, number, wanted, final, ready) {
  const current = JSON.parse(await gh(main, 'issue', 'view', number, '--json', 'labels')).labels.map(l => l.name || l);
  const remove = current.filter(l => !wanted.includes(l) &&
    (final ? l.startsWith('factory:') || l === ready : progress.includes(l) || l === 'factory:blocked'));
  const add = wanted.filter(l => !current.includes(l));
  if (remove.length || add.length) await gh(main, 'issue', 'edit', number,
    ...(remove.length ? ['--remove-label', remove.join(',')] : []),
    ...(add.length ? ['--add-label', add.join(',')] : []));
}

function progressLabels(s, t) {
  const step = t.step || '';
  const wanted = [];
  if (step.includes('review')) wanted.push('factory:reviewing');
  if (step.includes('test-')) wanted.push('factory:testing');
  if (!wanted.length && /fix|conflict/.test(step)) wanted.push('factory:fixing');
  if (/^implement/.test(step)) wanted.push('factory:implementing');
  const target = wanted.join();
  if (!target || requested.get(t) === target) return;
  requested.set(t, target);
  const name = '#' + t.ticket + ' progress labels ' + target;
  // Serialize changes for one issue without blocking runner polling or other tickets.
  const previous = s.progressUpdates.get(t.ticket) || Promise.resolve();
  const update = previous.then(() => {
    if (requested.get(t) === target) return attempt(t, name, () => labels(s.main, String(t.ticket), wanted));
  });
  s.progressUpdates.set(t.ticket, update);
  update.then(() => {
    if (s.progressUpdates.get(t.ticket) === update) s.progressUpdates.delete(t.ticket);
  });
}

async function finalize(s, c, rows, settings) {
  const done = c.actions ||= {};
  async function once(key, action) {
    if (Object.hasOwn(done, key)) return done[key];
    const result = await attempt(c, key, action);
    if (result === null) return; // an open child made parent closure unnecessary
    done[key] = result ?? false;
    s.save();
    return done[key];
  }
  function comment(n, body) {
    return once('comment #' + n, async () => {
      const marker = '<!-- factory:' + c.id + ':' + n + ' -->';
      const comments = await gh(s.main, 'api', 'repos/{owner}/{repo}/issues/' + n + '/comments', '--paginate', '--jq', '.[].body');
      if (!comments.includes(marker)) await gh(s.main, 'issue', 'comment', n, '--body', withoutSecrets(body + '\n\n' + marker));
      return true;
    });
  }
  async function close(n, body) {
    await comment(n, body);
    await once('close #' + n, async () => {
      await gh(s.main, 'issue', 'close', n, '--reason', 'completed');
      return true;
    });
  }
  for (const { t, state } of rows) {
    const n = String(t.ticket);
    if (c.archived?.[n]) continue; // a newer run owns the issue now
    const label = t.state === 'merged' ? (state.tested && !state.needs_human?.length ? 'done' : 'needs-human') : t.state;
    await s.progressUpdates.get(t.ticket);
    const updated = await once('labels #' + n, async () => {
      await labels(s.main, n, label === 'skipped' ? [] : ['factory:' + label], true, t.state === 'merged' ? settings.ready_label : null);
      return true;
    });
    if (updated && label !== 'skipped') t.final_label = 'factory:' + label;
    if (label === 'blocked') {
      const left = [...(t.how_to_clear || []), ...(t.problems || []), ...(state.what_to_test || [])].join(' ') || 'Resolve the failure and rerun the ticket.';
      await comment(n, 'Blocked: ' + (t.reason || 'unfinished').slice(0, 400) + '\nRemaining: ' + left.slice(0, 400) + '\nBranch: ' + t.branch);
    }
    if (settings.close_done && label === 'done') await close(n, 'Merged ' + t.commit + ' into ' + t.work_branch + '.');
  }
  if (settings.close_done) for (const parent of c.expanded_parents || []) {
    const n = String(parent);
    if (done['close #' + n]) continue;
    // A previous snapshot can be stale after a restart, even if the comment succeeded.
    const children = async () => {
      const pages = JSON.parse(await gh(s.main, 'api', 'repos/{owner}/{repo}/issues/' + n + '/sub_issues', '--paginate', '--slurp'));
      const list = pages.flat().map(x => ({ number: x.number, state: x.state }));
      done['sub-issues #' + n] = list;
      return list;
    };
    const ready = list => list?.length && list.every(x => x.state === 'closed');
    delete done['sub-issues #' + n];
    const list = await attempt(c, 'sub-issues #' + n, children);
    if (!ready(list)) continue;
    await comment(n, 'All sub-issues closed. This command included ' +
      list.filter(x => c.tickets.includes(x.number)).map(x => '#' + x.number).join(', ') + '.');
    await once('close #' + n, async () => {
      if (!ready(await children())) return null;
      await gh(s.main, 'issue', 'close', n, '--reason', 'completed');
      return true;
    });
  }
}

async function finishCommands(s) {
  if (s.completionError) throw s.completionError;
  s.finishing = true;
  try {
    for (const c of s.board.commands) {
      if (c.historical || s.completing.has(c) || c.report || !c.tickets.length) continue;
      if (!/^[a-zA-Z0-9_-]+$/.test(c.id)) { s.log('Invalid command id, skipping completion'); continue; }
      const tickets = c.tickets.map(n => c.archived?.[n]?.t || s.board.tickets.find(t => t.ticket === n && t.command === c.id));
      if (!tickets.every(t => ['merged', 'blocked', 'skipped'].includes(t?.state))) continue;
      const rows = tickets.map(t => {
        const state = c.archived?.[t.ticket]?.state || readJson(places(s.main, t.ticket).state);
        return { t, state: state && t.started && state.started >= t.started ? state : {} };
      });
      let settings;
      try { settings = loadSettings(s.main); } catch (e) { c.settings_error = e.message; settings = {}; }
      if (!c.docs) {
        try { c.docs = await docs(s, c, rows, settings); }
        catch (e) { c.docs = 'Failed: ' + e.message; }
        s.save();
      }
      // GitHub and report I/O can overlap the next ticket. Docs merges stay serialized.
      const pending = complete(s, c, rows, settings).catch(e => { s.completionError = e; })
        .finally(() => s.completing.delete(c));
      s.completing.set(c, pending);
    }
  } finally { s.finishing = false; }
}

async function complete(s, c, rows, settings) {
  await finalize(s, c, rows, settings);
  const file = path.join(s.at.runs, 'commands', c.id, 'report.md');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  writeWhole(file, withoutSecrets(await report(s, c, rows, settings)));
  c.report = slashes(file);
  c.finished = new Date().toISOString();
  delete c.archived;
  s.save();
  s.log('finished ' + c.id + ': ' + c.report);
}

module.exports = { progressLabels, finishCommands };
