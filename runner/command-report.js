'use strict';
const fs = require('fs');
const path = require('path');
const { places, gitOrFail, readText, readJson, ignoredFolder, findBash, spawnBash, slashes, leftovers } = require('./common.js');
const { writeWhole } = require('./process-lock.js');
const { removeWorktree } = require('./merge-ticket.js');
const { claimPort, portEnv, copyIgnored, runWorktreeSetup, setupResult } = require('./worktree-prep.js');

async function docs(s, c, rows, settings) {
  const merged = rows.filter(r => r.t.state === 'merged');
  if (!merged.length) return 'No merged tickets.';
  const project = readText(path.join(s.main, '.factory', 'project.md')).replace(/<!--[\s\S]*?-->/g, '');
  const instructions = project.split(/^##[ \t]+Docs[ \t]*\r?$/im)[1]?.split(/^#{1,2} /m)[0].trim();
  if (!c.docs_base && (!instructions || /^none\.?$/i.test(instructions))) return 'Skipped.';
  const at = places(s.main, 'docs-' + c.id);
  const workBranch = merged[0].t.work_branch;
  if (merged.some(r => r.t.work_branch !== workBranch)) throw new Error('Merged tickets have different work branches');
  fs.mkdirSync(at.folder, { recursive: true });
  const state = { problems: c.docs_problems ||= [] };
  if (!c.docs_commit) {
    if (!c.docs_base) {
      ignoredFolder(path.dirname(at.worktree));
      c.docs_base = gitOrFail(s.main, 'rev-parse', 'refs/heads/' + workBranch);
      s.save();
    }
    if (!fs.existsSync(path.join(at.worktree, '.git'))) {
      gitOrFail(s.main, 'worktree', 'add', '-b', at.branch, at.worktree, c.docs_base);
    }
    const port = claimPort(s.main, at.ticket, at.worktree);
    const task = path.join(at.folder, 'docs.task.md');
    const summary = path.join(at.folder, 'docs.summary.json');
    if (!fs.existsSync(summary)) {
      if (!c.docs_prepared) {
        try {
          if (c.docs_setup_started) {
            // Setup may have completed after the scheduler stopped. Never
            // repeat a command whose side effects are unknown.
            setupResult(at.folder, 'unknown', s.log, settings);
          } else {
            copyIgnored({ main: s.main, worktree: at.worktree, entries: settings.worktree_copy, problems: state.problems, log: s.log });
            if (settings.worktree_setup) {
              c.docs_setup_started = true;
              s.save();
              await runWorktreeSetup({ ticket: at.ticket, worktree: at.worktree, runsDir: at.runs, settings,
                log: s.log, lock: s.lock, env: portEnv(port) });
            }
          }
          c.docs_prepared = true;
          s.save();
        } catch (e) {
          if (e.problems) state.problems.push(...e.problems);
          throw e;
        }
      }
      const context = merged.map(({ t, state }) => [ '#' + t.ticket + ' ' + t.title + ' ' + t.commit,
        ...(state.summary || []), ...(state.notes || [])].join('\n')).join('\n\n');
      fs.writeFileSync(task, 'Only update documentation in this worktree. Check for earlier work and commit any changes.\n' +
        instructions + '\n\nMerged tickets for reference:\n' + context);
      const role = settings.roles.implementer;
      const engine = typeof role === 'string' ? role : role.simple || role.complex;
      const args = [path.join(__dirname, 'run-step.sh'), '--ticket', at.ticket, '--step', 'docs', '--role', 'implement',
        '--engine', engine, '--task', task, '--runs-dir', at.runs, '--max-turns', '20', '--timeout', '10m'].map(slashes);
      if (settings.max_budget_usd) args.push('--max-budget', String(settings.max_budget_usd));
      for (const rule of settings.allow?.implement || []) args.push('--allow', rule);
      findBash();
      const fd = fs.openSync(at.log, 'a');
      try {
        const worker = spawnBash(args, { cwd: at.worktree, env: portEnv(port), stdio: ['ignore', fd, fd] });
        await new Promise((resolve, reject) => {
          worker.on('error', reject);
          worker.on('close', resolve);
          if (worker.pid) s.lock.addStep('docs', worker.pid);
        });
      } finally { fs.closeSync(fd); s.lock.removeStep('docs'); }
    }
    const result = readJson(summary);
    if (!result?.ok) throw new Error((result?.status || 'Worker failed') + ' on ' + at.branch);
    await s.untilFree(at, () => {});
    if (!fs.existsSync(at.state)) {
      if (leftovers(at).length) throw new Error('Uncommitted changes on ' + at.branch);
      writeWhole(at.state, JSON.stringify({ ticket: at.ticket, command: c.id, title: 'Docs', status: 'done', work_branch: workBranch,
        branch: at.branch, base: c.docs_base, level: 'simple', merge_tries: 0, port, steps: [], tried: [], notes: [],
        what_to_test: [], suggestions: [], problems: [], engines_out: [] }));
    } else {
      const saved = readJson(at.state);
      if (saved && !saved.port) { saved.port = port; writeWhole(at.state, JSON.stringify(saved)); }
    }
    const entry = { ticket: at.ticket, command: c.id, work_branch: workBranch };
    const mergedDocs = await s.mergeBranch(entry, at, readJson(at.state), state.problems, settings.test_command);
    c.docs_commit = mergedDocs.commit;
    if (mergedDocs.old_failures.length) state.problems.push('Docs suite had existing failures: ' + mergedDocs.old_failures.join(', '));
    s.save();
  }
  try {
    await removeWorktree(at, { commit: c.docs_commit, state, log: s.log, begun: c.docs_removing,
      onBegin: () => { c.docs_removing = true; s.save(); } });
  } catch (e) { state.problems.push('Docs cleanup: ' + e.message); }
  return c.docs_commit === c.docs_base ? 'No changes.' : 'Merged ' + c.docs_commit;
}

async function usage(s, c) {
  if (!fs.existsSync(path.join(s.at.runs, 'usage.log'))) return 'No samples recorded.';
  try {
    findBash();
    const child = spawnBash([slashes(path.join(__dirname, 'plan-usage.sh')), 'report', '--since',
      String(c.options?.usage_since || Math.floor(Date.parse(c.requested) / 1000))], { cwd: s.main, stdio: ['ignore', 'pipe', 'ignore'] });
    let output = '';
    child.stdout.on('data', chunk => { output += chunk; });
    await new Promise((resolve, reject) => { child.on('error', reject); child.on('close', resolve); });
    const result = JSON.parse(output);
    return result.text || result.problem || 'Unavailable.';
  } catch { return 'Unavailable.'; }
}

async function report(s, c, rows, settings) {
  const lines = ['# Command ' + c.id, ''];
  const checks = new Map(), play = [], candidates = [], engines = new Set(), totals = new Map();
  let manualChecks = 0;
  const problems = [c.settings_error, c.shutdown_error, ...(c.docs_problems || []), ...(c.github_errors || [])].filter(Boolean);
  function count(step, level) {
    engines.add(step.engine);
    for (const key of ['Total', step.role || step.step, level].filter(Boolean)) {
      const item = totals.get(key) || { seconds: 0, cost: 0, missing: false };
      item.seconds += step.elapsed_s || 0;
      item.cost += step.cost_usd || 0;
      item.missing ||= step.cost_usd == null;
      totals.set(key, item);
    }
  }
  for (const { t, state } of rows) {
    const n = '#' + t.ticket, title = [n, t.title, t.commit?.slice(0, 10)].filter(Boolean).join(' ');
    lines.push('- ' + title + ' — ' + t.state + (t.final_label ? ', ' + t.final_label : '') + (t.reason ? ' (' + t.reason + ')' : '') +
      (c.actions['close ' + n] ? ', closed' : c.actions['close ' + n] === false ? ', closure failed' : '') + (state.level ? ', ' + state.level + ' ' + state.level_reason : '') +
      (state.escalated ? ', escalated ' + (state.escalation_reason || '') : '') + (state.suite?.startsWith('not run') ? ', suite ' + state.suite : ''));
    for (const step of state.steps || []) count(step, Object.hasOwn(step, 'level') ? step.level : state.level);
    for (const o of state.engines_out || []) lines.push('  - ' + o.engine + ' ran out during ' + o.step + (o.next ? ', switched to ' + o.next : ''));
    for (const p of new Set([...(state.problems || []), ...(t.problems || []), ...(t.github_errors || [])])) problems.push(n + ' ' + p);
    for (const note of [...(state.notes || []).filter(l => /consolidate:/i.test(l)), ...(state.suggestions || [])]) candidates.push(n + ' ' + note);
    if (t.state !== 'merged') continue;
    for (const check of state.needs_human || []) {
      manualChecks++;
      const match = /^\[([^\]]+)\]\s*(.*)$/.exec(check);
      const who = match?.[1] || 'Unassigned';
      if (!checks.has(who)) checks.set(who, []);
      checks.get(who).push(n + ' ' + (match ? match[2] : check));
    }
    if (!state.tested) {
      manualChecks += state.what_to_test?.length || 0;
      play.push(title + ' — reviewed but not play-tested\n' +
        ((state.what_to_test || []).map((test, i) => '  ' + (i + 1) + '. ' + test).join('\n') || '  No steps supplied.'));
    }
  }
  for (const n of c.expanded_parents || []) {
    const children = c.actions['sub-issues #' + n];
    const closed = c.actions['close #' + n];
    const status = Array.isArray(children) ? children.filter(x => x.state === 'open').length + ' open sub-issues' : 'not checked';
    lines.push('- Parent #' + n + ' — ' + (closed ? 'closed' : closed === false ? 'closure failed' : status));
  }
  const d = readJson(path.join(s.at.runs, 'docs-' + c.id, 'docs.summary.json'));
  const docsState = readJson(places(s.main, 'docs-' + c.id).state);
  for (const step of docsState?.steps || []) count(step, step.level);
  for (const suggestion of docsState?.suggestions || []) candidates.push('Docs ' + suggestion);
  problems.push(...(docsState?.problems || []));
  if (d) count({ ...d, role: 'docs' });
  lines.push('', 'Docs: ' + c.docs, 'Engines: ' + ([...engines].join(', ') || 'none'),
    'Plan usage: ' + (settings.usage_report === false ? 'Disabled.' : await usage(s, c)),
    '', '## Worker time and estimated cost (USD)',
    'For engines with a custom base URL, Claude Code estimates cost at Anthropic prices. Provider charges may differ.', '');
  for (const [key, item] of totals) lines.push('- ' + key + ': ' + item.seconds + 's, $' + item.cost.toFixed(4) + (item.missing ? ' (incomplete)' : ''));
  const groups = [...checks].map(([who, items]) => '[' + who + ']\n' + items.map(item => '  - ' + item).join('\n'));
  for (const [heading, list] of [['Consolidation candidates', candidates], ['Checks for you', groups], ['Play-test', play], ['Problems', [...new Set(problems)]]]) {
    lines.push('', '## ' + heading, '', list.length ? list.map(x => '- ' + x).join('\n') : 'None.');
  }
  return { text: lines.join('\n') + '\n', manualChecks };
}

module.exports = { docs, report };
