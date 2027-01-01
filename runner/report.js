// report.js: a ticket's report.md, from its state.json: under one screen, so long lists and lines are cut,
// with where to read the rest. The runner writes it, and the scheduler again once it has merged the ticket
// or failed to.
'use strict';
const { slashes } = require('./common.js');

const MERGED_SUITE = {
  passed: 'The test suite passed on exactly this commit.',
  'old failures': 'The test suite still fails on it, but with nothing new.',
  none: 'No test command is set, so it was merged without running a test suite.',
};

function reportText(at, state) {
  const cut = (text, length = 220) => { const t = text.replace(/\s+/g, ' ').trim(); return t.length > length ? `${t.slice(0, length - 1)}…` : t; };
  const list = (lines, most) => [...lines.slice(0, most).map((l) => `- ${cut(l)}`),
    ...(lines.length > most ? [`- … and ${lines.length - most} more, in ${slashes(at.state)}`] : [])];
  const isMerged = state.status === 'merged'; // then commit is the merged one, and merged_suite how its suite went
  const isDone = state.status === 'done' || isMerged, isOut = state.status === 'out_of_usage';
  const switched = state.engines_out.filter((o) => o.next).map((o) => `${o.engine} ran out of usage in ${o.step}; ${o.next} took over.`);
  const checks = state.tested ? state.needs_human : state.what_to_test;
  // Keep the complete output path and every skipped copy even when the
  // setup command has already filled the eight-line problem summary.
  const preparation = state.problems.filter(p => /^(worktree_copy:|Full worktree setup output:)/.test(p));
  const problems = state.problems.filter(p => !preparation.includes(p));
  if (isDone && !/^(pass|not run \(no test command\))$/.test(state.suite)) problems.push(`The test suite: ${state.suite}`);
  if (state.suite === 'pass' && state.suite_old_failures.length) {
    problems.push(`The test suite still fails, as before this ticket: ${state.suite_old_failures.join('; ')}`);
  }
  problems.push(...state.notes.map((n) => `From the implementer: ${n}`));
  return [
    cut(`# #${state.ticket} ${state.title}: ${isOut ? 'out of usage' : state.status}`, 120), '',
    ...(isDone ? [] : [`${isOut ? 'Out of usage' : 'Blocked'}: ${cut(state.reason, 600)}`, '']),
    ...(isOut ? ["The ticket isn't blocked. What it has so far is kept, and it can go on once there is usage again.", ''] : []),
    ...(state.warning ? [`Warning: ${state.warning}`, ''] : []),
    isMerged ? `Commit: ${state.commit} on ${state.branch}, merged into ${state.work_branch}. Not pushed. ${MERGED_SUITE[state.merged_suite] || ''}`.trim()
      : `Commit: ${state.commit || 'none'} on ${state.branch}, from ${state.work_branch}. Not merged or pushed.`, '',
    ...(switched.length ? [cut(switched.join(' ')), ''] : []),
    '## What now works', '',
    ...(isDone ? [cut(state.summary.join(' '), 600) || 'The implementer gave no summary.']
      : [`Nothing to rely on yet: the ticket is ${isOut ? 'not finished' : 'blocked'}.`]), '',
    '## Checks for you', '',
    ...(isDone && !state.tested ? ['Reviewed, but nobody has tried it out yet.'] : []),
    ...(!isDone ? ['None until it is finished.'] : checks.length ? list(checks, 7) : ['None.']), '',
    '## Problems left', '',
    ...preparation.map(p => `- ${p.replace(/[\r\n]/g, ' ')}`),
    ...(problems.length ? list(problems, 8) : preparation.length ? [] : ['None.']), '',
    ...(!isDone && state.tried.length ? ['## What was tried', '', ...list(state.tried, 6), ''] : []),
    `Worktree: ${state.worktree}${isMerged ? ' (removed after the merge; the branch is kept)' : ''}`,
    `Details: ${slashes(at.folder)}/`, ''].join('\n');
}

module.exports = { reportText };
